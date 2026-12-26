// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import CryptoKit
import Foundation

/// Non-secret suggestions, never capabilities. The caller must explicitly reauthenticate
/// and the service must verify a fresh mount, exact components and directory inode.
struct CinemaNASGrantHints {
    struct Row: Codable, Equatable {
        var share:String, parts:[String]
        static func ==(lhs:Self,rhs:Self)->Bool { lhs.share.utf8.elementsEqual(rhs.share.utf8) && lhs.parts.map{Data($0.utf8)} == rhs.parts.map{Data($0.utf8)} }
    }
    let directory:URL
    private var limit:Int {64*1024}
    private func valid(_ row:Row)->Bool {
        row.parts.count<=128 && ([row.share]+row.parts).allSatisfy { s in
            !s.isEmpty && s != "." && s != ".." && s.utf8.count<=255 && !s.contains("/") && !s.contains("\\") && !s.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
        }
    }
    private func inDirectory<T>(_ host:String,_ user:String,_ body:(Int32,String)throws->T)throws->T {
        let fd=open(directory.path,O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW_ANY);guard fd>=0 else {throw CocoaError(.fileReadNoPermission)};defer {close(fd)}
        var info=stat();guard fstat(fd,&info)==0, info.st_uid==geteuid(), info.st_mode&0o077==0 else {throw CocoaError(.fileReadNoPermission)}
        let key=SHA256.hash(data:Data(("grant-hints-v1\0"+host+"\0"+user).utf8)).map{String(format:"%02x",$0)}.joined()
        return try body(fd,"grants-"+key+".json")
    }
    private func read(_ dir:Int32,_ name:String)throws->[Row] {
        let fd=openat(dir,name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK);guard fd>=0 else {if errno==ENOENT{return []};throw CocoaError(.fileReadNoPermission)};defer {close(fd)}
        var info=stat();guard fstat(fd,&info)==0, info.st_uid==geteuid(), info.st_mode&S_IFMT==S_IFREG,info.st_nlink==1,info.st_mode&0o077==0,info.st_size<=limit,info.st_size>0 else {throw CocoaError(.fileReadNoPermission)}
        let input=FileHandle(fileDescriptor:fd,closeOnDealloc:false);var bytes=Data()
        while bytes.count<=limit {guard let chunk=try input.read(upToCount:min(8192,limit+1-bytes.count)),!chunk.isEmpty else {break};bytes.append(chunk)}
        guard bytes.count==info.st_size else {throw CocoaError(.fileReadCorruptFile)}
        let rows=try JSONDecoder().decode([Row].self,from:bytes);guard rows.count<=64,rows.allSatisfy(valid) else {throw CocoaError(.fileReadCorruptFile)};return rows
    }
    func load(host:String,user:String)throws->[Row] {try inDirectory(host,user){try read($0,$1)}}
    func update(host:String,user:String,row:Row?,add:Bool)throws {
        try inDirectory(host,user) {dir,name in
            guard flock(dir,LOCK_EX|LOCK_NB)==0 else {throw CocoaError(.fileWriteUnknown)};defer {_=flock(dir,LOCK_UN)}
            var rows=try read(dir,name)
            if let row { guard valid(row) else {throw CocoaError(.fileWriteUnknown)}; rows.removeAll{$0==row}; if add {rows.append(row)} } else {rows=[]}
            if rows.isEmpty {guard unlinkat(dir,name,0)==0 || errno==ENOENT else {throw CocoaError(.fileWriteUnknown)};return}
            let bytes=try JSONEncoder().encode(rows); guard rows.count<=64,bytes.count<=limit else {throw CocoaError(.fileWriteOutOfSpace)}
            let tmp=".grant-"+UUID().uuidString,fd=openat(dir,tmp,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0o600)
            guard fd>=0 else {throw CocoaError(.fileWriteUnknown)};defer {close(fd);_=unlinkat(dir,tmp,0)}
            try FileHandle(fileDescriptor:fd,closeOnDealloc:false).write(contentsOf:bytes)
            guard fsync(fd)==0,renameat(dir,tmp,dir,name)==0 else {throw CocoaError(.fileWriteUnknown)}
        }
    }
}
