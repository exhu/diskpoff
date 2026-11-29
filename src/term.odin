// Minimal terminal layer: raw mode, signals, keyboard input and ANSI output.
package main

import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:terminal/ansi"
import "core:unicode/utf8"

Key_Code :: enum {
	Unknown,
	Char,
	Escape,
	Enter,
	Up,
	Down,
	Page_Up,
	Page_Down,
	Home,
	End,
}

Key :: struct {
	code: Key_Code,
	char: rune, // valid for .Char
}

// How long to wait for the rest of an escape sequence before taking ESC as a key.
@(private = "file")
ESCAPE_TIMEOUT_MS :: 40

@(private = "file")
original_termios: posix.termios

@(private = "file")
quit_flag: bool

@(private = "file")
resize_flag: bool

quit_requested :: proc() -> bool {
	return sync.atomic_load(&quit_flag)
}

// Returns whether the terminal was resized since the previous call.
take_resize :: proc() -> bool {
	return sync.atomic_exchange(&resize_flag, false)
}

@(private = "file")
handle_signal :: proc "c" (signal: posix.Signal) {
	if int(signal) == int(posix.SIGWINCH) {
		sync.atomic_store(&resize_flag, true)
	} else {
		sync.atomic_store(&quit_flag, true)
	}
}

@(private = "file")
install_signal_handlers :: proc() {
	action: posix.sigaction_t
	action.sa_handler = handle_signal
	// No SA_RESTART: a signal must interrupt poll()
	signals := [?]posix.Signal{posix.Signal(posix.SIGWINCH), .SIGINT, .SIGTERM, posix.Signal(posix.SIGHUP)}
	for signal in signals {
		posix.sigaction(signal, &action, nil)
	}
}

terminal_write :: proc(s: string) {
	_, _ = os.write_string(os.stdout, s)
}

terminal_enter :: proc() -> bool {
	if posix.tcgetattr(posix.STDIN_FILENO, &original_termios) != .OK {
		return false
	}

	raw := original_termios
	raw.c_lflag -= {.ICANON, .ECHO, .IEXTEN} // ISIG stays on
	raw.c_iflag -= {.IXON, .ICRNL}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0

	install_signal_handlers()
	if posix.tcsetattr(posix.STDIN_FILENO, .TCSAFLUSH, &raw) != .OK {
		return false
	}

	terminal_write(ansi.CSI + ansi.DECASB_ENTER + ansi.CSI + ansi.DECTCEM_HIDE + ansi.CSI + ansi.DECAWM_OFF)
	return true
}

terminal_leave :: proc() {
	RESTORE ::
		ansi.CSI + ansi.RESET + ansi.SGR +
		ansi.CSI + ansi.DECAWM_ON +
		ansi.CSI + ansi.DECTCEM_SHOW +
		ansi.CSI + ansi.DECASB_EXIT
	terminal_write(RESTORE)
	posix.tcsetattr(posix.STDIN_FILENO, .TCSAFLUSH, &original_termios)
}

// Throws away input that has not been read yet
discard_input :: proc() {
	posix.tcflush(posix.STDIN_FILENO, .TCIFLUSH)
}

// Returns true if stdin has data (or hung up) within `timeout_ms`.
@(private = "file")
input_ready :: proc(timeout_ms: i32) -> bool {
	fds := [1]posix.pollfd{{fd = posix.STDIN_FILENO, events = {.IN}}}
	return posix.poll(raw_data(fds[:]), len(fds), timeout_ms) > 0
}

@(private = "file")
decode_sequence :: proc(parameters: string, final: byte) -> Key_Code {
	switch final {
	case 'A':
		return .Up
	case 'B':
		return .Down
	case 'H':
		return .Home
	case 'F':
		return .End
	case '~':
		switch parameters {
		case "1", "7":
			return .Home
		case "4", "8":
			return .End
		case "5":
			return .Page_Up
		case "6":
			return .Page_Down
		}
	}
	return .Unknown
}

// Decodes the first key of `input`. A `consumed` of 0 means that the input ends in
// the middle of a sequence; the key is then what the input means if nothing follows.
parse_key :: proc(input: []byte) -> (key: Key, consumed: int) {
	if len(input) == 0 {
		return {}, 0
	}

	switch input[0] {
	case '\r', '\n':
		return {code = .Enter}, 1
	case 0x1b:
		if len(input) == 1 {
			return {code = .Escape}, 0
		}
		switch input[1] {
		case '[', 'O':
		case 0x1b:
			return {code = .Escape}, 1
		case:
			if !utf8.full_rune(input[1:]) {
				return {}, 0
			}
			_, size := utf8.decode_rune(input[1:])
			return {}, 1 + size // Alt+key
		}
		// Parameters, followed by a final byte in the range '@'..'~'
		for i := 2; i < len(input); i += 1 {
			if input[i] >= '@' && input[i] <= '~' {
				return {code = decode_sequence(string(input[2:i]), input[i])}, i + 1
			}
		}
		return {}, 0
	}

	if !utf8.full_rune(input) {
		return {}, 0
	}
	char, size := utf8.decode_rune(input)
	if char == utf8.RUNE_ERROR {
		return {}, size
	}
	return {code = .Char, char = char}, size
}

// Waits up to `timeout_ms` for input and appends all decoded keys to `keys`.
// Returns false when the input is closed.
read_keys :: proc(keys: ^[dynamic]Key, timeout_ms: i32) -> bool {
	if !input_ready(timeout_ms) {
		return true
	}

	buffer: [256]byte
	n, err := os.read(os.stdin, buffer[:])
	if n <= 0 || err != nil {
		return false
	}

	start := 0
	for start < n {
		key, consumed := parse_key(buffer[start:n])
		if consumed > 0 {
			append(keys, key)
			start += consumed
			continue
		}

		// Incomplete: wait shortly for the rest
		n = copy(buffer[:], buffer[start:n])
		start = 0
		if n < len(buffer) && input_ready(ESCAPE_TIMEOUT_MS) {
			more, more_err := os.read(os.stdin, buffer[n:])
			if more > 0 && more_err == nil {
				n += more
				continue
			}
		}
		append(keys, key)
		break
	}
	return true
}
