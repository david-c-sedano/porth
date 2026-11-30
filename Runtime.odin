
package porth

import "base:runtime"
import "core:os"
import "core:time"
import "core:sys/posix"
import "core:sys/windows"

basic_syscall_handler :: proc "sysv" (jit: ^x86_Jit, number: u64, args: [^]u64, count: u64) -> u64 {

    Host_Call :: enum u64 {
        EXIT        = 0,
        WRITE       = 1,
        SLEEP       = 2,
        IS_TERMINAL = 3,
        RAW_MODE    = 4,
        POLL_CHAR   = 5,
    }

    context = runtime.default_context()
    switch Host_Call(number) {
    case .EXIT:
        if count != 1 {
            return HOST_ERROR
        }
        restore_terminal()
        os.exit(int(transmute(i64) args[0]))

    case .WRITE:
        if count != 3 {
            return HOST_ERROR
        }
        fd := args[0]
        ptr := cast([^]u8) uintptr(args[1])
        size := args[2]
        if size > u64(max(int)) {
            return HOST_ERROR
        }
        if ptr == nil && size != 0 { 
            return HOST_ERROR
        }

        file: ^os.File
        switch fd {
        case 1: file = os.stdout
        case 2: file = os.stderr
        // no writing to file system for now!
        case: return HOST_ERROR
        }

        if size == 0 { 
            return 0
        }
        n, err := os.write(file, ptr[:int(size)])
        if err != nil { 
            return HOST_ERROR
        }
        return u64(n)

    case .SLEEP:
        if count != 1 {
            return HOST_ERROR
        }
        ms := args[0]
        if ms > u64(max(i64)) / u64(time.Millisecond) {
            return HOST_ERROR
        }
        time.sleep(time.Duration(ms) * time.Millisecond)
        return 0

    case .IS_TERMINAL:
        if count != 0 {
            return HOST_ERROR
        }
        return u64(is_terminal())

    case .RAW_MODE:
        if count != 1 {
            return HOST_ERROR
        }
        if !terminal_raw(args[0] != 0) {
            return HOST_ERROR
        }
        return 0

    case .POLL_CHAR:
        if count != 0 {
            return HOST_ERROR
        }
        return poll_char()

    case: return HOST_ERROR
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
            return HOST_ERROR
        }
        buf: [1]u8
        n := posix.read(posix.STDIN_FILENO, raw_data(buf[:]), 1)
        if n != 1 {
            return HOST_ERROR
        }
        if buf[0] > 127 {
            return HOST_ERROR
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
            return HOST_ERROR
        }
        stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)

        for {
            event: windows.INPUT_RECORD
            count: u32
            if !windows.PeekConsoleInputW(stdin, &event, 1, &count) {
                return HOST_ERROR
            }
            if count == 0 {
                return HOST_ERROR
            }
            if !windows.ReadConsoleInputW(stdin, &event, 1, &count) {
                return HOST_ERROR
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
