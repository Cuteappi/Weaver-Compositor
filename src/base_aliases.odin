// Names from src/base, as package wc knows them. `input` is a pointer to base.input, so
// input.mouse reads as before; the other variables are used as base.backend, base.g_context...
package wc

import "wc:base"

Input       :: base.Input
Backend     :: base.Backend
time_ns     :: base.time_ns
child_track :: base.child_track
data_file   :: base.data_file

input := &base.input
