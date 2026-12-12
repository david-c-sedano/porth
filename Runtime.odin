
package porth

import "base:runtime"
import "core:os"
import "core:time"
import "core:sys/posix"
import "core:sys/windows"

Syscall :: enum u64 {
    EXIT         = 0,
    WRITE        = 1,
    SLEEP        = 2,
    IS_TERMINAL  = 3,
    RAW_MODE     = 4,
    POLL_CHAR    = 5,
    GET_CWD      = 6,
    RESOLVE_PATH = 7,
    IS_DIR       = 8,
    READ_FILE    = 9,
    WRITE_FILE   = 10,
    MKDIR        = 11,
    REMOVE_ITEM  = 12,
    RENAME_ITEM  = 13,
}
SYS_ERROR :: ~u64(0)

basic_syscall_handler :: proc "sysv" (jit: ^x86_Jit, number: u64, args: [^]u64, count: u64) -> u64 {
    context = jit.odin_ctx 

    get_bytes :: proc(addr,size: u64) -> ([]u8, bool) {
        if size > u64(max(int)) {
            return nil, false
        }
        if size == 0 {
            return nil, true
        }
        if addr == 0 {
            return nil, false
        }
        ptr := cast([^]u8) uintptr(addr)
        return ptr[:int(size)], true
    }

    get_path :: proc(addr,size: u64) -> (string, bool) {
        bytes, ok := get_bytes(addr,size)
        if !ok || len(bytes) == 0 {
            return "", false
        }
        for b in bytes {
            if b == 0 {
                return "", false
            }
        }
        return string(bytes), true
    }

    switch Syscall(number) {
    case .EXIT:
        if count != 1 {
            return SYS_ERROR
        }
        restore_terminal()
        os.exit(int(transmute(i64) args[0]))

    case .WRITE:
        if count != 3 {
            return SYS_ERROR
        }
        fd := args[0]
        ptr := cast([^]u8) uintptr(args[1])
        size := args[2]
        if size > u64(max(int)) {
            return SYS_ERROR
        }
        if ptr == nil && size != 0 { 
            return SYS_ERROR
        }

        file: ^os.File
        switch fd {
        case 1: file = os.stdout
        case 2: file = os.stderr
        // file writes handled by `WRITE_FILE`
        case: return SYS_ERROR
        }

        if size == 0 { 
            return 0
        }
        n, err := os.write(file, ptr[:int(size)])
        if err != nil { 
            return SYS_ERROR
        }
        return u64(n)

    case .SLEEP:
        if count != 1 {
            return SYS_ERROR
        }
        ms := args[0]
        if ms > u64(max(i64)) / u64(time.Millisecond) {
            return SYS_ERROR
        }
        time.sleep(time.Duration(ms) * time.Millisecond)
        return 0

    case .IS_TERMINAL:
        if count != 0 {
            return SYS_ERROR
        }
        return u64(is_terminal())

    case .RAW_MODE:
        if count != 1 {
            return SYS_ERROR
        }
        if !terminal_raw(args[0] != 0) {
            return SYS_ERROR
        }
        return 0

    case .POLL_CHAR:
        if count != 0 {
            return SYS_ERROR
        }
        return poll_char()

    case .GET_CWD:
        if count != 2 {
            return SYS_ERROR
        }
        dest, ok := get_bytes(args[0], args[1])
        if !ok {
            return SYS_ERROR
        }

        cwd, err := os.get_working_directory(context.allocator)
        if err != nil {
            return SYS_ERROR
        }
        defer delete(cwd)
        if len(cwd) > len(dest) {
            return SYS_ERROR
        }
        copy(dest, cwd)
        return u64(len(cwd))

    case .RESOLVE_PATH:
        if count != 6 {
            return SYS_ERROR
        }
        path, path_ok := get_path(args[0], args[1])
        cwd, cwd_ok := get_path(args[2], args[3])
        dest, dest_ok := get_bytes(args[4], args[5])
        if !path_ok || !cwd_ok || !dest_ok {
            return SYS_ERROR
        }
        if !os.is_absolute_path(cwd) {
            return SYS_ERROR
        }

        resolved: string
        if os.is_absolute_path(path) {
            result, err := os.clean_path(path, context.allocator)
            if err != nil {
                return SYS_ERROR
            }
            resolved = result
        } else {
            // pisses me off
            when ODIN_OS == .Windows {
                if os.volume_name(path) != "" || os.is_path_separator(path[0]) {
                    return SYS_ERROR
                }
            }

            result, err := os.join_path({ cwd, path }, context.allocator)
            if err != nil {
                return SYS_ERROR
            }
            resolved = result
        }
        defer delete(resolved)

        if len(resolved) > len(dest) {
            return SYS_ERROR
        }
        copy(dest, resolved)
        return u64(len(resolved))

    case .IS_DIR:
        if count != 2 {
            return SYS_ERROR
        }
        path, ok := get_path(args[0], args[1])
        if !ok {
            return SYS_ERROR
        }
        return u64(os.is_directory(path))

    case .READ_FILE:
        if count != 4 {
            return SYS_ERROR
        }
        path, path_ok := get_path(args[0], args[1])
        dest, dest_ok := get_bytes(args[2], args[3])
        if !path_ok || !dest_ok {
            return SYS_ERROR
        }

        data, err := os.read_entire_file(path, context.allocator)
        if err != nil {
            return SYS_ERROR
        }
        defer delete(data)
        if len(data) > len(dest) {
            return SYS_ERROR
        }
        copy(dest, data)
        return  u64(len(data))

    case .WRITE_FILE:
        if count != 4 {
            return SYS_ERROR
        }
        path, path_ok := get_path(args[0], args[1])
        data, data_ok := get_bytes(args[2], args[3])
        if !path_ok || !data_ok {
            return SYS_ERROR
        }
        if os.write_entire_file(path, data) != nil {
            return SYS_ERROR
        }
        return 0

    case .MKDIR:
        if count != 2 {
            return SYS_ERROR
        }
        path, ok := get_path(args[0], args[1])
        if !ok {
            return SYS_ERROR
        }
        if os.make_directory(path) != nil {
            return SYS_ERROR
        }
        return 0

    case .REMOVE_ITEM:
        if count != 2 {
            return SYS_ERROR
        }
        path, ok := get_path(args[0], args[1])
        if !ok {
            return SYS_ERROR
        }
        if os.remove_all(path) != nil {
            return SYS_ERROR
        }
        return 0

    case .RENAME_ITEM:
        if count != 4 {
            return SYS_ERROR
        }
        new_path, new_ok := get_path(args[0], args[1])
        old_path, old_ok := get_path(args[2], args[3])
        if !new_ok || !old_ok {
            return SYS_ERROR
        }
        if os.rename(old_path, new_path) != nil {
            return SYS_ERROR
        }
        return 0

    case: return SYS_ERROR
    }
}

when ODIN_OS == .Linux {
    original_mode: posix.termios
    raw_enabled: bool

    is_terminal :: proc() -> bool {
        mode: posix.termios
        return posix.tcgetattr(posix.STDIN_FILENO, &mode) == .OK
    }

    terminal_raw :: proc(enabled: bool) -> bool {
        if enabled == raw_enabled {
            return true
        }
        if enabled {
            if posix.tcgetattr(posix.STDIN_FILENO, &original_mode) != .OK {
                return false
            }
            mode := original_mode
            mode.c_lflag -= { .ECHO, .ICANON }
            mode.c_cc[.VMIN] = 0
            mode.c_cc[.VTIME] = 0
            if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &mode) != .OK {
                return false
            }
        } else {
            if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &original_mode) != .OK {
                return false
            }
        }
        
        raw_enabled = enabled
        return true
    }

    poll_char :: proc() -> u64 {
        if !raw_enabled {
            return SYS_ERROR
        }
        buf: [1]u8
        n := posix.read(posix.STDIN_FILENO, raw_data(buf[:]), 1)
        if n != 1 {
            return SYS_ERROR
        }
        if buf[0] > 127 {
            return SYS_ERROR
        }
        return u64(buf[0])
    }

    prepare_terminal :: proc() {
        // easy
    }
    restore_terminal :: proc() {
        terminal_raw(false)
    }
}

when ODIN_OS == .Windows {
    original_input_mode: windows.DWORD
    original_output_mode: windows.DWORD
    raw_enabled: bool
    output_mode_saved: bool 

    is_terminal :: proc() -> bool {
        stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)
        mode: windows.DWORD
        return bool(windows.GetConsoleMode(stdin, &mode))
    }

    terminal_raw :: proc(enabled: bool) -> bool {
        if enabled == raw_enabled {
            return true
        }
        stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)
        if enabled {
            if !windows.GetConsoleMode(stdin, &original_input_mode) {
                return false
            }
            mode := original_input_mode
            mode &= ~windows.ENABLE_ECHO_INPUT
            mode &= ~windows.ENABLE_LINE_INPUT
            if !windows.SetConsoleMode(stdin, mode) {
                return false
            }
        } else {
            if !windows.SetConsoleMode(stdin, original_input_mode) {
                return false
            }
        }
        raw_enabled = enabled
        return true
    }

    poll_char :: proc() -> u64 {
        if !raw_enabled {
            return SYS_ERROR
        }
        stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)

        for {
            event: windows.INPUT_RECORD
            count: u32
            if !windows.PeekConsoleInputW(stdin, &event, 1, &count) {
                return SYS_ERROR
            }
            if count == 0 {
                return SYS_ERROR
            }
            if !windows.ReadConsoleInputW(stdin, &event, 1, &count) {
                return SYS_ERROR
            }

            if event.EventType != .KEY_EVENT {
                continue
            }
            key := event.Event.KeyEvent
            if !key.bKeyDown {
                continue
            }
            ch := key.uChar.UnicodeChar
            if ch == 0 || ch > 127 {
                continue
            }
            return u64(ch)
        }

        unreachable()
    }

    prepare_terminal :: proc() {
        stdout := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
        if !windows.GetConsoleMode(stdout, &original_output_mode) {
            return
        }
        mode := original_output_mode
        mode |= windows.ENABLE_PROCESSED_OUTPUT
        mode |= windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING
        output_mode_saved = bool(windows.SetConsoleMode(stdout, mode))
    }

    restore_terminal :: proc() {
        terminal_raw(false)
        if output_mode_saved {
            stdout := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
            if windows.SetConsoleMode(stdout, original_output_mode) {
                output_mode_saved = false
            }
        }
    }
}
