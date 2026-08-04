//
//  main.swift
//  dedupe
//
//  Created by Roy Hashimoto on 8/4/26.
//

import Foundation

#if os(macOS)
import Darwin
#endif

/// Checks if two files are APFS clones (share underlying physical storage blocks).
/// Returns 1 if clones, 0 if not clones, or -1 on error.
func checkIfAPFSClones(_ path1: String, _ path2: String) -> Int32 {
    var stat1 = Darwin.stat()
    var stat2 = Darwin.stat()

    if stat(path1, &stat1) != 0 || stat(path2, &stat2) != 0 {
        return -1
    }

    // Clones can only exist within the exact same APFS volume
    if stat1.st_dev != stat2.st_dev {
        return 0
    }

    // Same inode means hard links or exact same file, not clones
    if stat1.st_ino == stat2.st_ino {
        return 0
    }

    // Files of different sizes cannot be clones
    if stat1.st_size != stat2.st_size {
        return 0
    }

    // Zero-byte files have no physical storage blocks to share
    if stat1.st_size == 0 {
        return 0
    }

    let fd1 = open(path1, O_RDONLY)
    guard fd1 >= 0 else { return -1 }
    defer { close(fd1) }

    let fd2 = open(path2, O_RDONLY)
    guard fd2 >= 0 else { return -1 }
    defer { close(fd2) }

    var ext1 = log2phys()
    var ext2 = log2phys()
    ext1.l2p_devoffset = 0
    ext2.l2p_devoffset = 0

    let fcntlCmd = Int32(F_LOG2PHYS_EXT)

    if fcntl(fd1, fcntlCmd, &ext1) == 0 && fcntl(fd2, fcntlCmd, &ext2) == 0 {
        if ext1.l2p_devoffset != 0 && ext1.l2p_devoffset == ext2.l2p_devoffset {
            return 1
        }
        return 0
    } else {
        return -1
    }
}

/// Clones a file using APFS copy-on-write blocks via clonefile().
/// Returns 0 on success, or -1 on failure.
func cloneAPFSFile(srcPath: String, dstPath: String) -> Int32 {
    var st = Darwin.stat()
    if stat(srcPath, &st) != 0 {
        return -1
    }

    return clonefile(srcPath, dstPath, UInt32(CLONE_NOFOLLOW))
}

struct FileInfo {
    let path: String
    let size: Int64
}

func printUsage() {
    let usage = """
Usage: dedupe [options]

Deduplicate files using APFS cloning. Reads file paths from stdin, one per line.

Options:
  -n, --dry-run  Do everything except actually converting files to clones.
  -v, --verbose  Log already cloned files that do not need conversion. Log conversion
                 source and destination paths to stdout before performing conversion.
  -h, --help     Print usage information and exit.
"""
    print(usage)
}

func hashFile(atPath path: String) -> (hash: Int, size: Int64)? {
    var st = Darwin.stat()
    if stat(path, &st) != 0 {
        let errStr = String(cString: strerror(errno))
        fputs("Error: Could not stat file '\(path)': \(errStr)\n", stderr)
        return nil
    }

    // Ensure it's a regular file
    if (st.st_mode & S_IFMT) != S_IFREG {
        return nil
    }

    let fileSize = Int64(st.st_size)

    let fd = open(path, O_RDONLY)
    if fd < 0 {
        let errStr = String(cString: strerror(errno))
        fputs("Error: Could not open file '\(path)': \(errStr)\n", stderr)
        return nil
    }
    defer { close(fd) }

    var hasher = Hasher()
    let bufferSize = 64 * 1024
    var buffer = [UInt8](repeating: 0, count: bufferSize)

    while true {
        let bytesRead = read(fd, &buffer, bufferSize)
        if bytesRead <= 0 {
            if bytesRead < 0 {
                let errStr = String(cString: strerror(errno))
                fputs("Error: Read error for file '\(path)': \(errStr)\n", stderr)
                return nil
            }
            break
        }
        buffer.withUnsafeBufferPointer { bufferPtr in
            if let baseAddress = bufferPtr.baseAddress {
                let rawPtr = UnsafeRawBufferPointer(start: baseAddress, count: bytesRead)
                hasher.combine(bytes: rawPtr)
            }
        }
    }

    return (hasher.finalize(), fileSize)
}

/// Verifies whether two files have identical byte contents.
func filesHaveIdenticalContent(_ path1: String, _ path2: String) -> Bool {
    var stat1 = Darwin.stat()
    var stat2 = Darwin.stat()
    if stat(path1, &stat1) != 0 || stat(path2, &stat2) != 0 {
        return false
    }
    if stat1.st_size != stat2.st_size {
        return false
    }
    if stat1.st_dev == stat2.st_dev && stat1.st_ino == stat2.st_ino {
        return true
    }
    if stat1.st_size == 0 {
        return true
    }

    let fd1 = open(path1, O_RDONLY)
    guard fd1 >= 0 else { return false }
    defer { close(fd1) }

    let fd2 = open(path2, O_RDONLY)
    guard fd2 >= 0 else { return false }
    defer { close(fd2) }

    let bufferSize = 64 * 1024
    var buf1 = [UInt8](repeating: 0, count: bufferSize)
    var buf2 = [UInt8](repeating: 0, count: bufferSize)

    while true {
        let n1 = read(fd1, &buf1, bufferSize)
        let n2 = read(fd2, &buf2, bufferSize)
        if n1 != n2 { return false }
        if n1 <= 0 { break }
        if memcmp(&buf1, &buf2, n1) != 0 { return false }
    }
    return true
}

func main() {
    var dryRun = false
    var verbose = false

    let args = Array(CommandLine.arguments.dropFirst())
    for arg in args {
        switch arg {
        case "-n", "--dry-run":
            dryRun = true
        case "-v", "--verbose":
            verbose = true
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            fputs("Error: Unknown option '\(arg)'\n", stderr)
            printUsage()
            exit(1)
        }
    }

    var inputPathsCount = 0
    var sizeGroups: [Int64: [String]] = [:]

    while let line = readLine(strippingNewline: true) {
        if line.isEmpty {
            continue
        }
        inputPathsCount += 1

        var st = Darwin.stat()
        if stat(line, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFREG {
                sizeGroups[Int64(st.st_size), default: []].append(line)
            }
        } else {
            let errStr = String(cString: strerror(errno))
            fputs("Error: Could not stat file '\(line)': \(errStr)\n", stderr)
        }
    }

    var uniqueContentGroupsCount = 0
    var totalEligibleBytes: Int64 = 0

    for (_, paths) in sizeGroups {
        if paths.count <= 1 {
            uniqueContentGroupsCount += paths.count
            continue
        }

        // Hash files of identical size
        var hashGroups: [Int: [FileInfo]] = [:]
        for path in paths {
            if let result = hashFile(atPath: path) {
                let info = FileInfo(path: path, size: result.size)
                hashGroups[result.hash, default: []].append(info)
            }
        }

        for (_, groupFiles) in hashGroups {
            if groupFiles.count <= 1 {
                uniqueContentGroupsCount += groupFiles.count
                continue
            }

            // Subgroup candidates by actual byte-level content equality
            var identicalContentGroups: [[FileInfo]] = []
            for file in groupFiles {
                var added = false
                for i in 0..<identicalContentGroups.count {
                    let rep = identicalContentGroups[i][0]
                    if filesHaveIdenticalContent(file.path, rep.path) {
                        identicalContentGroups[i].append(file)
                        added = true
                        break
                    }
                }
                if !added {
                    identicalContentGroups.append([file])
                }
            }

            uniqueContentGroupsCount += identicalContentGroups.count

            // Process each group of verified identical files
            for contentGroup in identicalContentGroups {
                if contentGroup.count <= 1 {
                    continue
                }

                // Group files in this content group into clone sets
                var cloneSets: [[FileInfo]] = []
                for file in contentGroup {
                    var added = false
                    for i in 0..<cloneSets.count {
                        let rep = cloneSets[i][0]
                        if checkIfAPFSClones(file.path, rep.path) == 1 {
                            cloneSets[i].append(file)
                            added = true
                            break
                        }
                    }
                    if !added {
                        cloneSets.append([file])
                    }
                }

                // Find the largest set of clones
                var maxIdx = 0
                var maxSize = cloneSets[0].count
                for i in 1..<cloneSets.count {
                    if cloneSets[i].count > maxSize {
                        maxSize = cloneSets[i].count
                        maxIdx = i
                    }
                }

                let targetSet = cloneSets[maxIdx]
                let sourceFile = targetSet[0]

                // Log already cloned files that do not need conversion
                if verbose && targetSet.count > 1 {
                    for file in targetSet.dropFirst() {
                        print("Already cloned: \(file.path)")
                    }
                }

                // Convert remaining files in the content group to clones
                for i in 0..<cloneSets.count {
                    if i == maxIdx {
                        continue
                    }
                    for dstFile in cloneSets[i] {
                        totalEligibleBytes += dstFile.size

                        if verbose {
                            print("Cloning \(sourceFile.path) to \(dstFile.path)")
                        }

                        if !dryRun {
                            let tmpPath = dstFile.path + ".tmp." + UUID().uuidString

                            // Perform APFS clone to tmpPath
                            let cloneResult = cloneAPFSFile(srcPath: sourceFile.path, dstPath: tmpPath)
                            if cloneResult != 0 {
                                let errStr = String(cString: strerror(errno))
                                fputs("Error: Failed to clone '\(sourceFile.path)' to '\(tmpPath)': \(errStr)\n", stderr)
                                continue
                            }

                            // Rename tmpPath to dstFile.path
                            if rename(tmpPath, dstFile.path) != 0 {
                                let errStr = String(cString: strerror(errno))
                                fputs("Error: Failed to rename '\(tmpPath)' to '\(dstFile.path)': \(errStr)\n", stderr)
                                unlink(tmpPath)
                                continue
                            }
                        }
                    }
                }
            }
        }
    }

    let totalEligibleKB = totalEligibleBytes / 1024

    print("Input file paths: \(inputPathsCount)")
    print("Unique files: \(uniqueContentGroupsCount)")
    print("Eligible size: \(totalEligibleKB) KB")
}

main()

