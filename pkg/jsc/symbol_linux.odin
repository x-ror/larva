#+build linux
package jsc

import "core:sys/posix"

// private_symbol resolves a symbol of this process by name, nil when no loaded library
// exports it. A static reference to a private JSC symbol would make a JSC without it fail
// to link or load; looked up, its absence is an answer, and each caller decides what it
// latches. A nil handle is RTLD_DEFAULT on glibc: the search order the linker itself uses.
@(private)
private_symbol :: proc "contextless" (name: cstring) -> rawptr {
	return posix.dlsym(nil, name)
}
