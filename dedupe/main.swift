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

// Direct binding to Darwin clonefile syscall
@_silgen_name("clonefile")
private func sys_clonefile(_ src: UnsafePointer<CChar>, _ dst: UnsafePointer<CChar>, _ flags: UInt32) -> Int32

/// Checks if two files are APFS clones (share underlying physical storage blocks).
/// Returns 1 if clones, 0 if not clones, or -1 on error.
func checkIfAPFSClones(_ path1: String, _ path2: String) -> Int32 {
  var stat1 = Darwin.stat()
  var stat2 = Darwin.stat()
  
  if (path1.withCString { cPath in stat(cPath, &stat1) } != 0) ||
     (path2.withCString { cPath in stat(cPath, &stat2) } != 0) {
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
    
    let fd1 = Darwin.open(path1, O_RDONLY)
    let fd2 = Darwin.open(path2, O_RDONLY)
    
    if fd1 < 0 || fd2 < 0 {
        if fd1 >= 0 { Darwin.close(fd1) }
        if fd2 >= 0 { Darwin.close(fd2) }
        return -1
    }
    defer {
        Darwin.close(fd1)
        Darwin.close(fd2)
    }
    
    var ext1 = log2phys()
    var ext2 = log2phys()
    ext1.l2p_devoffset = 0
    ext2.l2p_devoffset = 0
    
    let fcntlCmd = Int32(F_LOG2PHYS_EXT)
    
    if Darwin.fcntl(fd1, fcntlCmd, &ext1) == 0 && Darwin.fcntl(fd2, fcntlCmd, &ext2) == 0 {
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
    if (srcPath.withCString { cPath in stat(cPath, &st) } != 0) {
        return -1
    }
    
    return srcPath.withCString { srcPtr in
        return dstPath.withCString { dstPtr in
            return sys_clonefile(srcPtr, dstPtr, 0)
        }
    }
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
    if (path.withCString { cPath in stat(cPath, &st)} != 0) {
        fputs("Error: Could not stat file '\(path)'\n", stderr)
        return nil
    }
    
    // Ensure it's a regular file
    if (st.st_mode & S_IFMT) != S_IFREG {
        return nil
    }
    
    let fileSize = Int64(st.st_size)
    
    let fd = Darwin.open(path, O_RDONLY)
    if fd < 0 {
        fputs("Error: Could not open file '\(path)'\n", stderr)
        return nil
    }
    defer { Darwin.close(fd) }
    
    var hasher = Hasher()
    let bufferSize = 64 * 1024
    var buffer = [UInt8](repeating: 0, count: bufferSize)
    
    while true {
        let bytesRead = Darwin.read(fd, &buffer, bufferSize)
        if bytesRead <= 0 {
            if bytesRead < 0 {
                fputs("Error: Read error for file '\(path)'\n", stderr)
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
    var hashGroups: [Int: [FileInfo]] = [:]
    
    while let line = readLine(strippingNewline: true) {
        if line.isEmpty {
            continue
        }
        inputPathsCount += 1
        if let result = hashFile(atPath: line) {
            let info = FileInfo(path: line, size: result.size)
            hashGroups[result.hash, default: []].append(info)
        }
    }
    
    let uniqueFilesCount = hashGroups.count
    var totalEligibleBytes: Int64 = 0
    
    for (_, groupFiles) in hashGroups {
        if groupFiles.count <= 1 {
            continue
        }
        
        // Group files in this hash group into clone sets
        var cloneSets: [[FileInfo]] = []
        for file in groupFiles {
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
        
        // Convert remaining files in the hash group to clones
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
                    let tmpPath = dstFile.path + ".dupe"
                    
                    // Check if tmpPath already exists (error if it does)
                    if Darwin.access(tmpPath, F_OK) == 0 {
                        fputs("Error: Temporary file '\(tmpPath)' already exists\n", stderr)
                        continue
                    }
                    
                    // Perform APFS clone to tmpPath
                    let cloneResult = cloneAPFSFile(srcPath: sourceFile.path, dstPath: tmpPath)
                    if cloneResult != 0 {
                        fputs("Error: Failed to clone '\(sourceFile.path)' to '\(tmpPath)'\n", stderr)
                        continue
                    }
                    
                    // Rename tmpPath to dstFile.path
                    if Darwin.rename(tmpPath, dstFile.path) != 0 {
                        fputs("Error: Failed to rename '\(tmpPath)' to '\(dstFile.path)'\n", stderr)
                        Darwin.unlink(tmpPath)
                        continue
                    }
                }
            }
        }
    }
    
    let totalEligibleKB = totalEligibleBytes / 1024
    
    print("Input file paths: \(inputPathsCount)")
    print("Unique files: \(uniqueFilesCount)")
    print("Eligible size: \(totalEligibleKB) KB")
}

main()
