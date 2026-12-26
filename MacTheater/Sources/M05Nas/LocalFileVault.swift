// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation

/// Explicit per-uid store, independent of signing/CDHash. It does not protect against
/// a process with the same user's file access, root, or a backup containing key + records.
struct M05LocalFileVault {
    private let home: String
    private let suffix: [String]
    init() throws {
        guard getuid() != 0, getuid() == geteuid(), let dir=getpwuid(getuid())?.pointee.pw_dir else {throw M05SavedAccess.blocked}
        if let override=ProcessInfo.processInfo.environment["MT_NAS_VAULT_ROOT"], !override.isEmpty {
            // 1.5.0.18：只有开发快照会设此变量（dev support/NASLocalVault）；绝对路径、无 . / ..，
            // 末级目录仍是 0700 私有根，父目录沿用 withRoot 的属主/非组可写校验。未设时正式路径完全不变。
            guard override.hasPrefix("/"), !override.utf8.contains(0) else {throw M05SavedAccess.blocked}
            let parts=override.split(separator:"/",omittingEmptySubsequences:true)
            guard let leaf=parts.last, parts.allSatisfy({$0 != "." && $0 != ".."}) else {throw M05SavedAccess.blocked}
            home="/"+parts.dropLast().joined(separator:"/");suffix=[String(leaf)]
            return
        }
        home=String(cString:dir);suffix=["Library","Application Support","MacTheater","NASLocalVault"]
    }
    init(testHome: URL) { home=testHome.path;suffix=["Library","Application Support","MacTheater","NASLocalVault"] }
    private let limit=8192
    private static let keyName="master.key"
    private static let prefix=Data("MTNAS1".utf8)
    private func record(_ ref:String) throws -> String {
        let hash=ref.dropFirst(7)
        guard ref.hasPrefix("m05.ui."), hash.utf8.count==64, hash.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}) else {throw M05SavedAccess.blocked}
        return String(hash)+".gcm"
    }
    private func withRoot<T>(create:Bool, write:Bool,_ run:(Int32)throws->T)throws->T {
        let flags=O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC
        guard home.hasPrefix("/"), !home.utf8.contains(0) else{throw M05SavedAccess.blocked}
        let parts=home.split(separator:"/",omittingEmptySubsequences:true);guard !parts.isEmpty,parts.allSatisfy({$0 != "." && $0 != ".."}) else{throw M05SavedAccess.blocked}
        var dir=Darwin.open("/",flags);guard dir>=0 else{throw M05SavedAccess.blocked};defer{close(dir)}
        for part in parts {let next=openat(dir,String(part),flags);guard next>=0 else{throw M05SavedAccess.blocked};close(dir);dir=next}
        func verify(_ fd:Int32,_ privateRoot:Bool)throws {
            var st=stat();guard fstat(fd,&st)==0,st.st_uid==geteuid(), st.st_mode&S_IFMT==S_IFDIR,
                privateRoot ? (st.st_mode&0o7777==0o700) : (st.st_mode&0o022==0) else{throw M05SavedAccess.blocked}
        }
        try verify(dir,false)
        for name in suffix {
            if create && mkdirat(dir,name,0o700) != 0 && errno != EEXIST {throw M05SavedAccess.blocked}
            let next=openat(dir,name,flags);guard next>=0 else{throw errno==ENOENT ? M05SavedAccess.missing : .blocked as M05SavedAccess};close(dir);dir=next;try verify(dir,name==suffix.last)
        }
        var fs=statfs();guard fstatfs(dir,&fs)==0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {throw M05SavedAccess.blocked}
        guard flock(dir,write ? LOCK_EX : LOCK_SH)==0 else{throw M05SavedAccess.blocked};defer{_=flock(dir,LOCK_UN)}
        return try run(dir)
    }
    private func load(_ name:String,_ dir:Int32)throws->Data {
        let fd=openat(dir,name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK);guard fd>=0 else {throw errno==ENOENT ? M05SavedAccess.missing : .blocked as M05SavedAccess};defer{close(fd)}
        var st=stat();guard fstat(fd,&st)==0,st.st_uid==geteuid(),st.st_mode&S_IFMT==S_IFREG,st.st_mode&0o7777==0o600,st.st_nlink==1,st.st_size>0,st.st_size<=limit else{throw M05SavedAccess.blocked}
        var bytes=[UInt8](repeating:0,count:limit+1);defer{_=bytes.withUnsafeMutableBytes{$0.initializeMemory(as:UInt8.self,repeating:0)}}
        var used=0
        while used<bytes.count { let n=bytes.withUnsafeMutableBytes{Darwin.read(fd,$0.baseAddress!.advanced(by:used),$0.count-used)};if n<0 && errno==EINTR{continue};guard n>=0 else{throw M05SavedAccess.blocked};if n==0{break};used+=n }
        guard used==Int(st.st_size) else {throw M05SavedAccess.blocked};return Data(bytes.prefix(used))
    }
    private func publish(_ data:Data,name:String,dir:Int32,exclusive:Bool)throws {
        let tmp=".new-"+UUID().uuidString; let fd=openat(dir,tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600);guard fd>=0 else{throw M05SavedAccess.blocked};defer{close(fd);_=unlinkat(dir,tmp,0)}
        guard fchmod(fd,0o600)==0 else{throw M05SavedAccess.blocked}
        try data.withUnsafeBytes { ptr in var sent=0;while sent<ptr.count{let n=Darwin.write(fd,ptr.baseAddress!.advanced(by:sent),ptr.count-sent);if n<0 && errno==EINTR{continue};guard n>0 else{throw M05SavedAccess.blocked};sent+=n} }
        guard fsync(fd)==0 else{throw M05SavedAccess.blocked}
        if !exclusive { // Never follow or overwrite an unexpected inode, even in a private directory.
            var st=stat();if fstatat(dir,name,&st,AT_SYMLINK_NOFOLLOW)==0 {guard st.st_mode&S_IFMT==S_IFREG,st.st_nlink==1,st.st_uid==geteuid(),st.st_mode&0o7777==0o600 else{throw M05SavedAccess.blocked}}else if errno != ENOENT {throw M05SavedAccess.blocked}
        }
        guard renameatx_np(dir,tmp,dir,name,exclusive ? UInt32(RENAME_EXCL) : 0)==0 else {throw M05SavedAccess.blocked}
    }
    private func key(_ dir:Int32,create:Bool)throws->SymmetricKey {
        do {var data=try load(Self.keyName,dir);defer{data.resetBytes(in:0..<data.count)};guard data.count==32 else{throw M05SavedAccess.blocked};return SymmetricKey(data:data)}
        catch M05SavedAccess.missing where create {
            // Never regenerate a lost key in a vault containing existing ciphertext.
            let copy=dup(dir);guard copy>=0 else{throw M05SavedAccess.blocked};guard let listing=fdopendir(copy) else{close(copy);throw M05SavedAccess.blocked};defer{closedir(listing)}
            errno=0;while let e=readdir(listing){let n=withUnsafePointer(to:&e.pointee.d_name){$0.withMemoryRebound(to:CChar.self,capacity:Int(MAXNAMLEN)+1){String(cString:$0)}};if n != "." && n != ".." {throw M05SavedAccess.blocked};errno=0};guard errno==0 else {throw M05SavedAccess.blocked}
            let key=SymmetricKey(size:.bits256);var data=key.withUnsafeBytes{Data($0)};defer{data.resetBytes(in:0..<data.count)};try publish(data,name:Self.keyName,dir:dir,exclusive:true);return key
        }
    }
    /// Metadata only. Do not open, decrypt, or recreate the master key or ciphertext.
    func inspect(_ ref:String)throws {
        let file=try record(ref);try withRoot(create:false,write:false){dir in
            var st=stat()
            guard fstatat(dir,file,&st,AT_SYMLINK_NOFOLLOW)==0 else {throw errno==ENOENT ? M05SavedAccess.missing : .blocked as M05SavedAccess}
            guard st.st_mode&S_IFMT==S_IFREG,st.st_nlink==1,st.st_uid==geteuid(),st.st_mode&0o7777==0o600,st.st_size>0,st.st_size<=limit else {throw M05SavedAccess.blocked}
            guard fstatat(dir,Self.keyName,&st,AT_SYMLINK_NOFOLLOW)==0,st.st_mode&S_IFMT==S_IFREG,st.st_nlink==1,st.st_uid==geteuid(),st.st_mode&0o7777==0o600,st.st_size==32 else {throw M05SavedAccess.blocked}
        }
    }
    func read(_ ref:String)throws->String {
        let file=try record(ref);return try withRoot(create:false,write:false){dir in
            let blob=try load(file,dir);guard blob.starts(with:Self.prefix) else{throw M05SavedAccess.blocked}
            do {let box=try AES.GCM.SealedBox(combined:Data(blob.dropFirst(Self.prefix.count)));var clear=try AES.GCM.open(box,using:key(dir,create:false),authenticating:Self.prefix+Data(ref.utf8));defer{clear.resetBytes(in:0..<clear.count)};guard clear.count<=4096,let value=String(data:clear,encoding:.utf8),!value.isEmpty else{throw M05SavedAccess.blocked};return value} catch {throw M05SavedAccess.blocked}
        }
    }
    func save(_ value:String,_ ref:String)throws {
        let file=try record(ref);guard !value.isEmpty,value.utf8.count<=4096,!value.utf8.contains(0) else {throw M05SavedAccess.blocked}
        try withRoot(create:true,write:true){dir in
            var clear=Data(value.utf8);defer{clear.resetBytes(in:0..<clear.count)}
            let box=try AES.GCM.seal(clear,using:key(dir,create:true),authenticating:Self.prefix+Data(ref.utf8));guard let combined=box.combined else{throw M05SavedAccess.blocked};try publish(Self.prefix+combined,name:file,dir:dir,exclusive:false)
        }
    }
    func remove(_ ref:String)throws {
        let file=try record(ref);do{try withRoot(create:false,write:true){dir in
            var st=stat();guard fstatat(dir,file,&st,AT_SYMLINK_NOFOLLOW)==0 else{if errno==ENOENT{return};throw M05SavedAccess.blocked};guard st.st_mode&S_IFMT==S_IFREG,st.st_uid==geteuid(),st.st_nlink==1,st.st_mode&0o7777==0o600,unlinkat(dir,file,0)==0 else{throw M05SavedAccess.blocked}
        }}catch M05SavedAccess.missing{return}
    }
}
