//! Windows API declarations that the loop, the child process wrapper and the named pipe
//! transport call. Each one has the exact signature of the Windows SDK header named next to
//! it; std has few kernel32 bindings in this Zig version.

const std = @import("std");
const windows = std.os.windows;

pub const HANDLE = windows.HANDLE;
pub const DWORD = u32;
pub const ULONG = u32;
pub const BOOL = c_int;
pub const WCHAR = u16;

pub const INVALID_HANDLE_VALUE = windows.INVALID_HANDLE_VALUE;
pub const INFINITE: DWORD = 0xFFFF_FFFF;

// winerror.h
pub const ERROR_FILE_NOT_FOUND: DWORD = 2;
pub const ERROR_PATH_NOT_FOUND: DWORD = 3;
pub const ERROR_ACCESS_DENIED: DWORD = 5;
pub const ERROR_BAD_EXE_FORMAT: DWORD = 193;
pub const ERROR_HANDLE_EOF: DWORD = 38;
pub const ERROR_BROKEN_PIPE: DWORD = 109;
pub const ERROR_PIPE_BUSY: DWORD = 231;
pub const ERROR_PIPE_CONNECTED: DWORD = 535;
pub const ERROR_NO_DATA: DWORD = 232;
pub const ERROR_OPERATION_ABORTED: DWORD = 995;
pub const ERROR_IO_PENDING: DWORD = 997;
pub const WAIT_TIMEOUT: DWORD = 258;
pub const STILL_ACTIVE: DWORD = 259;

// winbase.h and fileapi.h
pub const GENERIC_READ: DWORD = 0x8000_0000;
pub const GENERIC_WRITE: DWORD = 0x4000_0000;
pub const OPEN_EXISTING: DWORD = 3;
pub const OPEN_ALWAYS: DWORD = 4;
pub const FILE_APPEND_DATA: DWORD = 0x4;
pub const FILE_SHARE_READ: DWORD = 0x1;
pub const FILE_SHARE_WRITE: DWORD = 0x2;
pub const FILE_FLAG_OVERLAPPED: DWORD = 0x4000_0000;
pub const SECURITY_IDENTIFICATION: DWORD = 0x0001_0000;
pub const SECURITY_SQOS_PRESENT: DWORD = 0x0010_0000;
pub const FILE_FLAG_FIRST_PIPE_INSTANCE: DWORD = 0x0008_0000;
pub const PIPE_ACCESS_INBOUND: DWORD = 0x1;
pub const PIPE_ACCESS_OUTBOUND: DWORD = 0x2;
pub const PIPE_ACCESS_DUPLEX: DWORD = 0x3;
pub const PIPE_TYPE_BYTE: DWORD = 0x0;
pub const PIPE_READMODE_BYTE: DWORD = 0x0;
pub const PIPE_WAIT: DWORD = 0x0;
pub const PIPE_NOWAIT: DWORD = 0x1;
pub const PIPE_REJECT_REMOTE_CLIENTS: DWORD = 0x8;
pub const PIPE_UNLIMITED_INSTANCES: DWORD = 255;
pub const HANDLE_FLAG_INHERIT: DWORD = 0x1;
pub const WT_EXECUTEONLYONCE: ULONG = 0x8;
pub const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
pub const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFF_FFFF;
pub const STARTF_USESTDHANDLES: DWORD = 0x100;

// winnt.h
pub const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
pub const SYNCHRONIZE: DWORD = 0x0010_0000;
pub const TOKEN_QUERY: DWORD = 0x0008;
pub const TOKEN_INFORMATION_CLASS_USER: c_int = 1;
pub const JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION: DWORD = 0x0000_0400;
pub const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x0000_2000;
pub const JOB_OBJECT_LIMIT_JOB_TIME: DWORD = 0x0000_0004;
pub const JOB_OBJECT_LIMIT_ACTIVE_PROCESS: DWORD = 0x0000_0008;
pub const JOB_OBJECT_LIMIT_JOB_MEMORY: DWORD = 0x0000_0200;
pub const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS: c_int = 9;
pub const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: usize = 0x0002_0002;
pub const SDDL_REVISION_1: DWORD = 1;

pub const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: DWORD = 0,
    OffsetHigh: DWORD = 0,
    hEvent: ?HANDLE = null,
};

pub const OVERLAPPED_ENTRY = extern struct {
    lpCompletionKey: usize,
    lpOverlapped: ?*OVERLAPPED,
    Internal: usize,
    dwNumberOfBytesTransferred: DWORD,
};

pub const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD,
    lpSecurityDescriptor: ?*anyopaque,
    bInheritHandle: BOOL,
};

pub const STARTUPINFOEXW = extern struct {
    StartupInfo: windows.STARTUPINFOW,
    lpAttributeList: ?*anyopaque,
};

pub const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64 = 0,
    PerJobUserTimeLimit: i64 = 0,
    LimitFlags: DWORD = 0,
    MinimumWorkingSetSize: usize = 0,
    MaximumWorkingSetSize: usize = 0,
    ActiveProcessLimit: DWORD = 0,
    Affinity: usize = 0,
    PriorityClass: DWORD = 0,
    SchedulingClass: DWORD = 0,
};

pub const IO_COUNTERS = extern struct {
    ReadOperationCount: u64 = 0,
    WriteOperationCount: u64 = 0,
    OtherOperationCount: u64 = 0,
    ReadTransferCount: u64 = 0,
    WriteTransferCount: u64 = 0,
    OtherTransferCount: u64 = 0,
};

pub const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
    IoInfo: IO_COUNTERS = .{},
    ProcessMemoryLimit: usize = 0,
    JobMemoryLimit: usize = 0,
    PeakProcessMemoryUsed: usize = 0,
    PeakJobMemoryUsed: usize = 0,
};

pub const SID_AND_ATTRIBUTES = extern struct {
    Sid: ?*anyopaque,
    Attributes: DWORD,
};

pub const WAITORTIMERCALLBACK =
    *const fn (context: ?*anyopaque, timer_or_wait_fired: u8) callconv(.winapi) void;

// ioapiset.h
pub extern "kernel32" fn CreateIoCompletionPort(
    FileHandle: HANDLE,
    ExistingCompletionPort: ?HANDLE,
    CompletionKey: usize,
    NumberOfConcurrentThreads: DWORD,
) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GetQueuedCompletionStatusEx(
    CompletionPort: HANDLE,
    lpCompletionPortEntries: [*]OVERLAPPED_ENTRY,
    ulCount: ULONG,
    ulNumEntriesRemoved: *ULONG,
    dwMilliseconds: DWORD,
    fAlertable: BOOL,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn PostQueuedCompletionStatus(
    CompletionPort: HANDLE,
    dwNumberOfBytesTransferred: DWORD,
    dwCompletionKey: usize,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetOverlappedResult(
    hFile: HANDLE,
    lpOverlapped: *OVERLAPPED,
    lpNumberOfBytesTransferred: *DWORD,
    bWait: BOOL,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn CancelIoEx(
    hFile: HANDLE,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;

// winbase.h (thread pool waits)
pub extern "kernel32" fn RegisterWaitForSingleObject(
    phNewWaitObject: *?HANDLE,
    hObject: HANDLE,
    Callback: WAITORTIMERCALLBACK,
    Context: ?*anyopaque,
    dwMilliseconds: ULONG,
    dwFlags: ULONG,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn UnregisterWaitEx(
    WaitHandle: HANDLE,
    CompletionEvent: ?HANDLE,
) callconv(.winapi) BOOL;

// handleapi.h, synchapi.h, errhandlingapi.h
pub extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetHandleInformation(
    hObject: HANDLE,
    dwMask: DWORD,
    dwFlags: DWORD,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateEventW(
    attributes: ?*SECURITY_ATTRIBUTES,
    manual_reset: BOOL,
    initial_state: BOOL,
    name: ?[*:0]const WCHAR,
) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn ResetEvent(event_handle: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleCtrlHandler(
    handler: *const fn (DWORD) callconv(.winapi) BOOL,
    add: BOOL,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn WaitForSingleObject(
    hHandle: HANDLE,
    dwMilliseconds: DWORD,
) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
pub extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;

// fileapi.h, namedpipeapi.h
pub extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const WCHAR,
    dwDesiredAccess: DWORD,
    dwShareMode: DWORD,
    lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
    dwCreationDisposition: DWORD,
    dwFlagsAndAttributes: DWORD,
    hTemplateFile: ?HANDLE,
) callconv(.winapi) HANDLE;
pub extern "kernel32" fn ReadFile(
    hFile: HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: DWORD,
    lpNumberOfBytesRead: ?*DWORD,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn WriteFile(
    hFile: HANDLE,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: DWORD,
    lpNumberOfBytesWritten: ?*DWORD,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const WCHAR) callconv(.winapi) DWORD;
pub extern "kernel32" fn CreateNamedPipeW(
    lpName: [*:0]const WCHAR,
    dwOpenMode: DWORD,
    dwPipeMode: DWORD,
    nMaxInstances: DWORD,
    nOutBufferSize: DWORD,
    nInBufferSize: DWORD,
    nDefaultTimeOut: DWORD,
    lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
) callconv(.winapi) HANDLE;
pub extern "kernel32" fn ConnectNamedPipe(
    hNamedPipe: HANDLE,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetNamedPipeClientProcessId(
    Pipe: HANDLE,
    ClientProcessId: *ULONG,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetNamedPipeServerProcessId(
    Pipe: HANDLE,
    ServerProcessId: *ULONG,
) callconv(.winapi) BOOL;

// processthreadsapi.h, jobapi2.h
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn OpenProcess(
    dwDesiredAccess: DWORD,
    bInheritHandle: BOOL,
    dwProcessId: DWORD,
) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn ResumeThread(hThread: HANDLE) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetProcessTimes(
    process: HANDLE,
    creation: *windows.FILETIME,
    exit: *windows.FILETIME,
    kernel: *windows.FILETIME,
    user: *windows.FILETIME,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetExitCodeProcess(
    hProcess: HANDLE,
    lpExitCode: *DWORD,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn InitializeProcThreadAttributeList(
    lpAttributeList: ?*anyopaque,
    dwAttributeCount: DWORD,
    dwFlags: DWORD,
    lpSize: *usize,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn UpdateProcThreadAttribute(
    lpAttributeList: *anyopaque,
    dwFlags: DWORD,
    Attribute: usize,
    lpValue: *const anyopaque,
    cbSize: usize,
    lpPreviousValue: ?*anyopaque,
    lpReturnSize: ?*usize,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteProcThreadAttributeList(
    lpAttributeList: *anyopaque,
) callconv(.winapi) void;
pub extern "kernel32" fn CreateJobObjectW(
    lpJobAttributes: ?*SECURITY_ATTRIBUTES,
    lpName: ?[*:0]const WCHAR,
) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn SetInformationJobObject(
    hJob: HANDLE,
    JobObjectInformationClass: c_int,
    lpJobObjectInformation: *const anyopaque,
    cbJobObjectInformationLength: DWORD,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn AssignProcessToJobObject(
    hJob: HANDLE,
    hProcess: HANDLE,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;

// securitybaseapi.h, processthreadsapi.h, sddl.h (advapi32)
pub extern "advapi32" fn OpenProcessToken(
    ProcessHandle: HANDLE,
    DesiredAccess: DWORD,
    TokenHandle: *?HANDLE,
) callconv(.winapi) BOOL;
pub extern "advapi32" fn GetTokenInformation(
    TokenHandle: HANDLE,
    TokenInformationClass: c_int,
    TokenInformation: ?*anyopaque,
    TokenInformationLength: DWORD,
    ReturnLength: *DWORD,
) callconv(.winapi) BOOL;
pub extern "advapi32" fn EqualSid(pSid1: *anyopaque, pSid2: *anyopaque) callconv(.winapi) BOOL;
pub extern "advapi32" fn ConvertSidToStringSidW(
    Sid: *anyopaque,
    StringSid: *?[*:0]WCHAR,
) callconv(.winapi) BOOL;
pub extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(
    StringSecurityDescriptor: [*:0]const WCHAR,
    StringSDRevision: DWORD,
    SecurityDescriptor: *?*anyopaque,
    SecurityDescriptorSize: ?*ULONG,
) callconv(.winapi) BOOL;
pub extern "advapi32" fn GetSecurityInfo(
    handle: HANDLE,
    ObjectType: c_int,
    SecurityInfo: DWORD,
    ppsidOwner: ?*?*anyopaque,
    ppsidGroup: ?*?*anyopaque,
    ppDacl: ?*?*anyopaque,
    ppSacl: ?*?*anyopaque,
    ppSecurityDescriptor: *?*anyopaque,
) callconv(.winapi) DWORD;
pub extern "advapi32" fn GetAce(
    pAcl: *anyopaque,
    dwAceIndex: DWORD,
    pAce: *?*anyopaque,
) callconv(.winapi) BOOL;
pub extern "advapi32" fn IsWellKnownSid(
    pSid: *anyopaque,
    WellKnownSidType: c_int,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileInformationByHandleEx(
    hFile: HANDLE,
    FileInformationClass: c_int,
    lpFileInformation: *anyopaque,
    dwBufferSize: DWORD,
) callconv(.winapi) BOOL;
