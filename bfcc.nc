import "std/io"
import "std/cli"
import "std/os"
import "std/fmt"
import "std/conv"
import "std/path"

// ============================================================
//  Memory layout:
//    0x400000 + 176   = code start
//    0x800000         = BSS tape (30,000 bytes)
// ============================================================

// ---- IR ----
enum Op {
    MovePtr(int),
    AddVal(int),
    AddAt(int, int), // (offset, delta)
    MulAdd(int, int), // (offset, factor from current cell)
    Scan(int),
    Output,
    OutputAt(int),
    Accept,
    AcceptAt(int),
    LoopStart,
    LoopEnd,
    SetZero,
    SetAt(int, int), // (offset, value)
}

// ---- Strip non-BF bytes ----
fn is_bf(byte b) -> bool {
    if b {
        byte(0x3E) -> { return true }
        byte(0x3C) -> { return true }
        byte(0x2B) -> { return true }
        byte(0x2D) -> { return true }
        byte(0x2E) -> { return true }
        byte(0x2C) -> { return true }
        byte(0x5B) -> { return true }
        byte(0x5D) -> { return true }
        _          -> { return false }
    }
    return false
}

fn strip_source(byte[] raw) -> byte[] {
    mut int count = 0
    for i in raw {
        if { is_bf(raw[i]) -> { count = count + 1 } _ -> {} }
    }
    mut byte[] out = io.buffer(count)
    mut int pos = 0
    for i in raw {
        if { is_bf(raw[i]) -> {
            out[pos] = raw[i]
            pos = pos + 1
        } _ -> {} }
    }
    return out
}

// ---- Validate brackets ----
fn validate_brackets(byte[] src) -> error {
    mut int depth = 0
    for i in src {
        if { src[i] == byte(0x5B) -> { depth = depth + 1 } _ -> {} }
        if { src[i] == byte(0x5D) -> {
            depth = depth - 1
            if { depth < 0 -> {
                return error("unmatched ']' at position {str(i)}")
            } _ -> {} }
        } _ -> {} }
    }
    if { depth != 0 -> {
        return error("{str(depth)} unmatched '['")
    } _ -> {} }
    return none
}

fn norm_u8(int val) -> int {
    return val & 0xFF
}

fn norm_delta(int delta) -> int {
    int v = delta & 0xFF
    if { v > 127 -> { return v - 256 } _ -> {} }
    return v
}

fn mk_set_op(int offset, int value) -> Op {
    int v = norm_u8(value)
    if { offset == 0 and v == 0 -> { return Op.SetZero } _ -> {} }
    return Op.SetAt(offset, v)
}

fn combine_linear_ops(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut int i = 0

    while i < ops.len {
        if ops[i] {
            Op.MovePtr(n) -> {
                mut int sum = n
                i = i + 1
                while i < ops.len {
                    mut bool merged = false
                    if ops[i] {
                        Op.MovePtr(m) -> {
                            sum = sum + m
                            i = i + 1
                            merged = true
                        }
                        _ -> {}
                    }
                    if { not merged -> { break } _ -> {} }
                }
                if { sum != 0 -> { out = out <> [Op.MovePtr(sum)] } _ -> {} }
                continue
            }

            Op.AddVal(n) -> {
                mut int sum = n
                i = i + 1
                while i < ops.len {
                    mut bool merged = false
                    if ops[i] {
                        Op.AddVal(m) -> {
                            sum = sum + m
                            i = i + 1
                            merged = true
                        }
                        _ -> {}
                    }
                    if { not merged -> { break } _ -> {} }
                }
                int d = norm_delta(sum)
                if { d != 0 -> { out = out <> [Op.AddVal(d)] } _ -> {} }
                continue
            }

            Op.AddAt(off, n) -> {
                mut int sum = n
                i = i + 1
                while i < ops.len {
                    mut bool merged = false
                    if ops[i] {
                        Op.AddAt(off2, m) -> {
                            if { off2 == off -> {
                                sum = sum + m
                                i = i + 1
                                merged = true
                            } _ -> {} }
                        }
                        _ -> {}
                    }
                    if { not merged -> { break } _ -> {} }
                }
                int d = norm_delta(sum)
                if {
                    d == 0 -> {}
                    off == 0 -> { out = out <> [Op.AddVal(d)] }
                    _ -> { out = out <> [Op.AddAt(off, d)] }
                }
                continue
            }

            _ -> {}
        }

        out = out <> [ops[i]]
        i = i + 1
    }

    return out
}

fn fold_set_ops(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut int i = 0

    while i < ops.len {
        if { i + 1 < ops.len -> {
            mut bool is_set = false
            mut int off = 0
            mut int base = 0

            if ops[i] {
                Op.SetZero -> {
                    is_set = true
                    off = 0
                    base = 0
                }
                Op.SetAt(o, v) -> {
                    is_set = true
                    off = o
                    base = v
                }
                _ -> {}
            }

            if { is_set -> {
                if ops[i + 1] {
                    Op.AddVal(d) -> {
                        if { off == 0 -> {
                            out = out <> [mk_set_op(off, base + d)]
                            i = i + 2
                            continue
                        } _ -> {} }
                    }
                    Op.AddAt(o2, d) -> {
                        if { o2 == off -> {
                            out = out <> [mk_set_op(off, base + d)]
                            i = i + 2
                            continue
                        } _ -> {} }
                    }
                    Op.SetZero -> {
                        if { off == 0 -> {
                            out = out <> [Op.SetZero]
                            i = i + 2
                            continue
                        } _ -> {} }
                    }
                    Op.SetAt(o2, v2) -> {
                        if { o2 == off -> {
                            out = out <> [mk_set_op(o2, v2)]
                            i = i + 2
                            continue
                        } _ -> {} }
                    }
                    _ -> {}
                }
            } _ -> {} }
        } _ -> {} }

        out = out <> [ops[i]]
        i = i + 1
    }

    return out
}

fn lower_multiply_loops(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut int i = 0

    while i < ops.len {
        mut bool is_loop_start = false
        if ops[i] {
            Op.LoopStart -> { is_loop_start = true }
            _ -> {}
        }

        if { not is_loop_start -> {
            out = out <> [ops[i]]
            i = i + 1
            continue
        } _ -> {} }

        mut int depth = 1
        mut int j = i + 1
        mut bool has_nested = false
        while j < ops.len and depth > 0 {
            if ops[j] {
                Op.LoopStart -> {
                    depth = depth + 1
                    has_nested = true
                }
                Op.LoopEnd -> {
                    depth = depth - 1
                }
                _ -> {}
            }
            j = j + 1
        }

        if { depth != 0 -> {
            out = out <> [ops[i]]
            i = i + 1
            continue
        } _ -> {} }

        int end = j - 1
        if { has_nested -> {
            mut int c = i
            while c <= end {
                out = out <> [ops[c]]
                c = c + 1
            }
            i = end + 1
            continue
        } _ -> {} }

        mut bool ok = true
        mut int[] offs = []
        mut int[] coeffs = []

        mut int k = i + 1
        while k < end {
            mut bool handled = false
            mut int off = 0
            mut int d = 0

            if ops[k] {
                Op.AddVal(n) -> {
                    handled = true
                    off = 0
                    d = n
                }
                Op.AddAt(o, n) -> {
                    handled = true
                    off = o
                    d = n
                }
                _ -> {}
            }

            if { not handled -> {
                ok = false
                break
            } _ -> {} }

            mut int idx = -1
            mut int t = 0
            while t < offs.len {
                if { offs[t] == off -> { idx = t break } _ -> {} }
                t = t + 1
            }

            if { idx < 0 -> {
                offs = offs <> [off]
                coeffs = coeffs <> [d]
            } _ -> {
                coeffs[idx] = coeffs[idx] + d
            } }

            k = k + 1
        }

        if { not ok -> {
            mut int c = i
            while c <= end {
                out = out <> [ops[c]]
                c = c + 1
            }
            i = end + 1
            continue
        } _ -> {} }

        mut int src_idx = -1
        mut int t = 0
        while t < offs.len {
            coeffs[t] = norm_delta(coeffs[t])
            if { offs[t] == 0 -> {
                src_idx = t
            } _ -> {} }
            t = t + 1
        }

        mut bool bad_src = false
        if { src_idx < 0 -> {
            bad_src = true
        } _ -> {
            if { coeffs[src_idx] != 0 - 1 -> { bad_src = true } _ -> {} }
        } }
        if { bad_src -> {
            mut int c = i
            while c <= end {
                out = out <> [ops[c]]
                c = c + 1
            }
            i = end + 1
            continue
        } _ -> {} }

        t = 0
        while t < offs.len {
            if { offs[t] != 0 and coeffs[t] != 0 -> {
                out = out <> [Op.MulAdd(offs[t], coeffs[t])]
            } _ -> {} }
            t = t + 1
        }
        out = out <> [Op.SetZero]

        i = end + 1
    }

    return out
}

fn lower_scan_loops(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut int i = 0

    while i < ops.len {
        mut bool is_loop_start = false
        if ops[i] {
            Op.LoopStart -> { is_loop_start = true }
            _ -> {}
        }

        if { not is_loop_start -> {
            out = out <> [ops[i]]
            i = i + 1
            continue
        } _ -> {} }

        mut int depth = 1
        mut int j = i + 1
        mut bool has_nested = false
        while j < ops.len and depth > 0 {
            if ops[j] {
                Op.LoopStart -> {
                    depth = depth + 1
                    has_nested = true
                }
                Op.LoopEnd -> {
                    depth = depth - 1
                }
                _ -> {}
            }
            j = j + 1
        }

        if { depth != 0 -> {
            out = out <> [ops[i]]
            i = i + 1
            continue
        } _ -> {} }

        int end = j - 1
        if { has_nested or end != i + 2 -> {
            mut int c = i
            while c <= end {
                out = out <> [ops[c]]
                c = c + 1
            }
            i = end + 1
            continue
        } _ -> {} }

        mut bool lowered = false
        if ops[i + 1] {
            Op.MovePtr(step) -> {
                if { step != 0 -> {
                    out = out <> [Op.Scan(step)]
                    lowered = true
                } _ -> {} }
            }
            _ -> {}
        }

        if { lowered -> {
            i = end + 1
            continue
        } _ -> {} }

        mut int c = i
        while c <= end {
            out = out <> [ops[c]]
            c = c + 1
        }
        i = end + 1
    }

    return out
}

fn schedule_linear_blocks(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut int pending_ptr = 0
    mut int i = 0

    while i < ops.len {
        mut bool linear = false
        if ops[i] {
            Op.MovePtr(n) -> {
                pending_ptr = pending_ptr + n
                linear = true
            }
            Op.AddVal(n) -> {
                int d = norm_delta(n)
                if { d != 0 -> {
                    int off = pending_ptr
                    if { off == 0 -> { out = out <> [Op.AddVal(d)] } _ -> { out = out <> [Op.AddAt(off, d)] } }
                } _ -> {} }
                linear = true
            }
            Op.AddAt(off, n) -> {
                int d = norm_delta(n)
                if { d != 0 -> {
                    int off2 = pending_ptr + off
                    if { off2 == 0 -> { out = out <> [Op.AddVal(d)] } _ -> { out = out <> [Op.AddAt(off2, d)] } }
                } _ -> {} }
                linear = true
            }
            Op.MulAdd(off, factor) -> {
                if { pending_ptr != 0 -> {
                    out = out <> [Op.MovePtr(pending_ptr)]
                    pending_ptr = 0
                } _ -> {} }
                out = out <> [Op.MulAdd(off, factor)]
                linear = true
            }
            Op.SetZero -> {
                out = out <> [mk_set_op(pending_ptr, 0)]
                linear = true
            }
            Op.SetAt(off, v) -> {
                out = out <> [mk_set_op(pending_ptr + off, v)]
                linear = true
            }
            Op.Output -> {
                out = out <> [Op.OutputAt(pending_ptr)]
                linear = true
            }
            Op.OutputAt(off) -> {
                out = out <> [Op.OutputAt(pending_ptr + off)]
                linear = true
            }
            Op.Accept -> {
                out = out <> [Op.AcceptAt(pending_ptr)]
                linear = true
            }
            Op.AcceptAt(off) -> {
                out = out <> [Op.AcceptAt(pending_ptr + off)]
                linear = true
            }
            _ -> {}
        }

        if { not linear -> {
            if { pending_ptr != 0 -> {
                out = out <> [Op.MovePtr(pending_ptr)]
                pending_ptr = 0
            } _ -> {} }
            out = out <> [ops[i]]
        } _ -> {} }

        i = i + 1
    }

    if { pending_ptr != 0 -> { out = out <> [Op.MovePtr(pending_ptr)] } _ -> {} }
    return out
}

fn propagate_known_values(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut bool known_cur = false
    mut int cur_val = 0
    mut int i = 0

    while i < ops.len {
        if ops[i] {
            Op.MovePtr(n) -> {
                known_cur = false
                out = out <> [Op.MovePtr(n)]
                i = i + 1
                continue
            }

            Op.AddVal(n) -> {
                if { known_cur -> {
                    cur_val = norm_u8(cur_val + n)
                    out = out <> [mk_set_op(0, cur_val)]
                } _ -> {
                    out = out <> [Op.AddVal(n)]
                } }
                i = i + 1
                continue
            }

            Op.AddAt(off, n) -> {
                if { known_cur and off == 0 -> {
                    cur_val = norm_u8(cur_val + n)
                    out = out <> [mk_set_op(0, cur_val)]
                } _ -> {
                    out = out <> [Op.AddAt(off, n)]
                } }
                i = i + 1
                continue
            }

            Op.MulAdd(off, factor) -> {
                if { known_cur and cur_val == 0 -> {
                    i = i + 1
                    continue
                } _ -> {} }
                if { known_cur and off == 0 -> {
                    cur_val = norm_u8(cur_val + cur_val * norm_delta(factor))
                    out = out <> [mk_set_op(0, cur_val)]
                    i = i + 1
                    continue
                } _ -> {} }
                out = out <> [Op.MulAdd(off, factor)]
                i = i + 1
                continue
            }

            Op.SetZero -> {
                if { known_cur and cur_val == 0 -> {
                    i = i + 1
                    continue
                } _ -> {} }
                known_cur = true
                cur_val = 0
                out = out <> [Op.SetZero]
                i = i + 1
                continue
            }

            Op.SetAt(off, v) -> {
                int nv = norm_u8(v)
                if {
                    off == 0 -> {
                        if { known_cur and cur_val == nv -> {
                            i = i + 1
                            continue
                        } _ -> {} }
                        known_cur = true
                        cur_val = nv
                        out = out <> [mk_set_op(0, nv)]
                    }
                    _ -> {
                        out = out <> [mk_set_op(off, nv)]
                    }
                }
                i = i + 1
                continue
            }

            Op.Accept -> {
                known_cur = false
                out = out <> [Op.Accept]
                i = i + 1
                continue
            }

            Op.AcceptAt(off) -> {
                if { off == 0 -> { known_cur = false } _ -> {} }
                out = out <> [Op.AcceptAt(off)]
                i = i + 1
                continue
            }

            Op.Output -> {
                out = out <> [Op.Output]
                i = i + 1
                continue
            }

            Op.OutputAt(off) -> {
                out = out <> [Op.OutputAt(off)]
                i = i + 1
                continue
            }

            Op.Scan(step) -> {
                known_cur = false
                out = out <> [Op.Scan(step)]
                i = i + 1
                continue
            }

            Op.LoopStart -> {
                if { known_cur and cur_val == 0 -> {
                    mut int depth = 1
                    mut int j = i + 1
                    while j < ops.len and depth > 0 {
                        if ops[j] {
                            Op.LoopStart -> { depth = depth + 1 }
                            Op.LoopEnd -> { depth = depth - 1 }
                            _ -> {}
                        }
                        j = j + 1
                    }
                    if { depth == 0 -> {
                        i = j
                        continue
                    } _ -> {} }
                } _ -> {} }
                out = out <> [Op.LoopStart]
                known_cur = false
                i = i + 1
                continue
            }

            Op.LoopEnd -> {
                out = out <> [Op.LoopEnd]
                known_cur = false
                i = i + 1
                continue
            }

            _ -> {}
        }

        out = out <> [ops[i]]
        i = i + 1
    }

    return out
}

fn optimize_balanced_pointer_runs(Op[] ops) -> Op[] {
    mut Op[] out = []
    mut int i = 0

    while i < ops.len {
        mut bool eligible = false
        if ops[i] {
            Op.MovePtr(_) -> { eligible = true }
            Op.AddVal(_)  -> { eligible = true }
            Op.SetZero    -> { eligible = true }
            _ -> {}
        }

        if { not eligible -> {
            out = out <> [ops[i]]
            i = i + 1
            continue
        } _ -> {} }

        int start = i
        mut int j = i
        mut int net = 0
        while j < ops.len {
            mut bool in_run = false
            if ops[j] {
                Op.MovePtr(n) -> {
                    net = net + n
                    in_run = true
                }
                Op.AddVal(_) -> { in_run = true }
                Op.SetZero   -> { in_run = true }
                _ -> {}
            }
            if { not in_run -> { break } _ -> {} }
            j = j + 1
        }

        if { net != 0 -> {
            while i < j {
                out = out <> [ops[i]]
                i = i + 1
            }
            continue
        } _ -> {} }

        mut int ptr = 0
        mut int k = start
        while k < j {
            if ops[k] {
                Op.MovePtr(n) -> {
                    ptr = ptr + n
                }
                Op.AddVal(n) -> {
                    if { ptr == 0 -> { out = out <> [Op.AddVal(n)] } _ -> { out = out <> [Op.AddAt(ptr, n)] } }
                }
                Op.SetZero -> {
                    out = out <> [mk_set_op(ptr, 0)]
                }
                _ -> {}
            }
            k = k + 1
        }

        i = j
    }

    return out
}

// ---- Optimize: bytes -> Op[] ----
fn optimize(byte[] src) -> Op[] {
    mut Op[] ops = []
    mut int i = 0

    while i < src.len {
        byte b = src[i]

        // [-] or [+] pattern
        if { b == byte(0x5B) -> {
            if { i + 2 < src.len -> {
                byte mid = src[i + 1]
                byte close = src[i + 2]
                bool is_clear = (mid == byte(0x2D) or mid == byte(0x2B)) and close == byte(0x5D)
                if { is_clear -> {
                    ops = ops <> [Op.SetZero]
                    i = i + 3
                    continue
                } _ -> {} }
            } _ -> {} }
            ops = ops <> [Op.LoopStart]
            i = i + 1
            continue
        } _ -> {} }

        if { b == byte(0x5D) -> {
            ops = ops <> [Op.LoopEnd]
            i = i + 1
            continue
        } _ -> {} }

        // RLE > <
        if { b == byte(0x3E) or b == byte(0x3C) -> {
            mut int delta = 0
            while i < src.len {
                if { src[i] == byte(0x3E) -> {
                    delta = delta + 1
                    i = i + 1
                } src[i] == byte(0x3C) -> {
                    delta = delta - 1
                    i = i + 1
                } _ -> { break } }
            }
            if { delta != 0 -> { ops = ops <> [Op.MovePtr(delta)] } _ -> {} }
            continue
        } _ -> {} }

        // RLE + -
        if { b == byte(0x2B) or b == byte(0x2D) -> {
            mut int delta = 0
            while i < src.len {
                if { src[i] == byte(0x2B) -> {
                    delta = delta + 1
                    i = i + 1
                } src[i] == byte(0x2D) -> {
                    delta = delta - 1
                    i = i + 1
                } _ -> { break } }
            }
            if { delta != 0 -> { ops = ops <> [Op.AddVal(delta)] } _ -> {} }
            continue
        } _ -> {} }

        // . ,
        if b {
            byte(0x2E) -> { ops = ops <> [Op.Output] }
            byte(0x2C) -> { ops = ops <> [Op.Accept] }
            _ -> {}
        }
        i = i + 1
    }

    ops = combine_linear_ops(ops)
    ops = optimize_balanced_pointer_runs(ops)
    ops = combine_linear_ops(ops)
    ops = lower_multiply_loops(ops)
    ops = combine_linear_ops(ops)
    ops = lower_scan_loops(ops)
    ops = schedule_linear_blocks(ops)
    ops = combine_linear_ops(ops)
    ops = fold_set_ops(ops)
    ops = propagate_known_values(ops)
    ops = fold_set_ops(ops)
    ops = combine_linear_ops(ops)

    return ops
}

// ---- Code buffer ----
struct CodeBuf {
    byte[] data,
    int pos,

    pub fn new(int capacity) -> CodeBuf {
        return CodeBuf{.data = io.buffer(capacity), .pos = 0}
    }

    mut fn b(self, int val) {
        self.data[self.pos] = byte(val)
        self.pos = self.pos + 1
    }

    mut fn emit_le32(self, int val) {
        self.data[self.pos]     = byte(val & 0xFF)
        self.data[self.pos + 1] = byte((val >> 8) & 0xFF)
        self.data[self.pos + 2] = byte((val >> 16) & 0xFF)
        self.data[self.pos + 3] = byte((val >> 24) & 0xFF)
        self.pos = self.pos + 4
    }

    mut fn emit_le64(self, int val) {
        self.data[self.pos]     = byte(val & 0xFF)
        self.data[self.pos + 1] = byte((val >> 8) & 0xFF)
        self.data[self.pos + 2] = byte((val >> 16) & 0xFF)
        self.data[self.pos + 3] = byte((val >> 24) & 0xFF)
        self.data[self.pos + 4] = byte((val >> 32) & 0xFF)
        self.data[self.pos + 5] = byte((val >> 40) & 0xFF)
        self.data[self.pos + 6] = byte((val >> 48) & 0xFF)
        self.data[self.pos + 7] = byte((val >> 56) & 0xFF)
        self.pos = self.pos + 8
    }

    mut fn patch_le32(self, int offset, int val) {
        self.data[offset]     = byte(val & 0xFF)
        self.data[offset + 1] = byte((val >> 8) & 0xFF)
        self.data[offset + 2] = byte((val >> 16) & 0xFF)
        self.data[offset + 3] = byte((val >> 24) & 0xFF)
    }

    mut fn patch_rel8(self, int offset, int val) {
        self.data[offset] = byte(val & 0xFF)
    }

    mut fn emit_cmp_cell_zero(self) {
        self.b(0x41)  self.b(0x80)  self.b(0x3C)  self.b(0x24)  self.b(0x00)
    }

    mut fn emit_load_al_cell(self, int offset) {
        if {
            offset == 0 -> {
                self.b(0x41)  self.b(0x8A)  self.b(0x04)  self.b(0x24)
            }
            offset >= 0 - 128 and offset < 128 -> {
                self.b(0x41)  self.b(0x8A)  self.b(0x44)  self.b(0x24)  self.b(offset & 0xFF)
            }
            _ -> {
                self.b(0x41)  self.b(0x8A)  self.b(0x84)  self.b(0x24)
                self.emit_le32(offset)
            }
        }
    }

    mut fn emit_store_al_cell(self, int offset) {
        if {
            offset == 0 -> {
                self.b(0x41)  self.b(0x88)  self.b(0x04)  self.b(0x24)
            }
            offset >= 0 - 128 and offset < 128 -> {
                self.b(0x41)  self.b(0x88)  self.b(0x44)  self.b(0x24)  self.b(offset & 0xFF)
            }
            _ -> {
                self.b(0x41)  self.b(0x88)  self.b(0x84)  self.b(0x24)
                self.emit_le32(offset)
            }
        }
    }

    mut fn emit_jnz_back(self, int target) {
        int off8 = target - (self.pos + 2)
        if { off8 >= 0 - 128 and off8 < 128 -> {
            self.b(0x75)  self.b(off8 & 0xFF)
            return
        } _ -> {} }

        int off32 = target - (self.pos + 6)
        self.b(0x0F)  self.b(0x85)
        self.emit_le32(off32)
    }

    mut fn emit_jmp_back(self, int target) {
        int off8 = target - (self.pos + 2)
        if { off8 >= 0 - 128 and off8 < 128 -> {
            self.b(0xEB)  self.b(off8 & 0xFF)
            return
        } _ -> {} }

        int off32 = target - (self.pos + 5)
        self.b(0xE9)
        self.emit_le32(off32)
    }

    mut fn emit_move_ptr(self, int n) {
        if {
            n > 0 and n < 128 -> {
                self.b(0x49)  self.b(0x83)  self.b(0xC4)  self.b(n)
            }
            n < 0 and n > 0 - 128 -> {
                self.b(0x49)  self.b(0x83)  self.b(0xEC)  self.b(0 - n)
            }
            n > 0 -> {
                self.b(0x49)  self.b(0x81)  self.b(0xC4)
                self.emit_le32(n)
            }
            _ -> {
                self.b(0x49)  self.b(0x81)  self.b(0xEC)
                self.emit_le32(0 - n)
            }
        }
    }

    mut fn emit_flush_out_unchecked(self) {
        self.b(0xB8)  self.b(0x01)  self.b(0x00)  self.b(0x00)  self.b(0x00)
        self.b(0xBF)  self.b(0x01)  self.b(0x00)  self.b(0x00)  self.b(0x00)
        self.b(0x4C)  self.b(0x89)  self.b(0xEE)
        self.b(0x89)  self.b(0xDA)
        self.b(0x0F)  self.b(0x05)
        self.b(0x31)  self.b(0xDB)
        self.b(0x4D)  self.b(0x89)  self.b(0xEF)
    }

    mut fn emit_flush_out_if_pending(self) {
        self.b(0x83)  self.b(0xFB)  self.b(0x00)
        int jz_pos = self.pos
        self.b(0x74)  self.b(0x00)
        self.emit_flush_out_unchecked()
        int done_pos = self.pos
        self.patch_rel8(jz_pos + 1, done_pos - (jz_pos + 2))
    }

    mut fn emit_output_at(self, int offset) {
        self.emit_load_al_cell(offset)
        self.b(0x41)  self.b(0x88)  self.b(0x07)
        self.b(0x49)  self.b(0xFF)  self.b(0xC7)
        self.b(0xFF)  self.b(0xC3)
        self.b(0x81)  self.b(0xFB)
        self.emit_le32(4096)

        int jne_pos = self.pos
        self.b(0x75)  self.b(0x00)
        self.emit_flush_out_unchecked()
        int done_pos = self.pos
        self.patch_rel8(jne_pos + 1, done_pos - (jne_pos + 2))
    }

    mut fn emit_accept_at(self, int offset) {
        self.emit_flush_out_if_pending()

        self.b(0x41)  self.b(0x83)  self.b(0xF8)  self.b(0x00)
        int jne_have_pos = self.pos
        self.b(0x75)  self.b(0x00)

        self.b(0x31)  self.b(0xC0)
        self.b(0x31)  self.b(0xFF)
        self.b(0x4C)  self.b(0x89)  self.b(0xD6)
        self.b(0xBA)
        self.emit_le32(4096)
        self.b(0x0F)  self.b(0x05)
        self.b(0x83)  self.b(0xF8)  self.b(0x00)
        int jle_done_pos = self.pos
        self.b(0x7E)  self.b(0x00)
        self.b(0x41)  self.b(0x89)  self.b(0xC0)
        self.b(0x4D)  self.b(0x89)  self.b(0xD6)

        int have_pos = self.pos
        self.b(0x41)  self.b(0x8A)  self.b(0x06)
        self.emit_store_al_cell(offset)
        self.b(0x49)  self.b(0xFF)  self.b(0xC6)
        self.b(0x41)  self.b(0xFF)  self.b(0xC8)

        int done_pos = self.pos
        self.patch_rel8(jne_have_pos + 1, have_pos - (jne_have_pos + 2))
        self.patch_rel8(jle_done_pos + 1, done_pos - (jle_done_pos + 2))
    }

    mut fn emit_add_al_cell(self, int offset, bool is_sub) {
        mut int opcode = 0x00
        if { is_sub -> { opcode = 0x28 } _ -> {} }

        if {
            offset == 0 -> {
                self.b(0x41)  self.b(opcode)  self.b(0x04)  self.b(0x24)
            }
            offset >= 0 - 128 and offset < 128 -> {
                self.b(0x41)  self.b(opcode)  self.b(0x44)  self.b(0x24)  self.b(offset & 0xFF)
            }
            _ -> {
                self.b(0x41)  self.b(opcode)  self.b(0x84)  self.b(0x24)
                self.emit_le32(offset)
            }
        }
    }

    mut fn emit_add_cell(self, int offset, int delta) {
        int d = norm_delta(delta)
        if { d == 0 -> { return } _ -> {} }

        if { d == 1 -> {
            if {
                offset == 0 -> {
                    self.b(0x41)  self.b(0xFE)  self.b(0x04)  self.b(0x24)
                }
                offset >= 0 - 128 and offset < 128 -> {
                    self.b(0x41)  self.b(0xFE)  self.b(0x44)  self.b(0x24)  self.b(offset & 0xFF)
                }
                _ -> {
                    self.b(0x41)  self.b(0xFE)  self.b(0x84)  self.b(0x24)
                    self.emit_le32(offset)
                }
            }
            return
        } _ -> {} }

        if { d == 0 - 1 -> {
            if {
                offset == 0 -> {
                    self.b(0x41)  self.b(0xFE)  self.b(0x0C)  self.b(0x24)
                }
                offset >= 0 - 128 and offset < 128 -> {
                    self.b(0x41)  self.b(0xFE)  self.b(0x4C)  self.b(0x24)  self.b(offset & 0xFF)
                }
                _ -> {
                    self.b(0x41)  self.b(0xFE)  self.b(0x8C)  self.b(0x24)
                    self.emit_le32(offset)
                }
            }
            return
        } _ -> {} }

        bool is_sub = d < 0
        mut int imm = 0
        if { is_sub -> { imm = (0 - d) & 0xFF } _ -> { imm = d & 0xFF } }

        if {
            offset == 0 -> {
                if { is_sub -> {
                    self.b(0x41)  self.b(0x80)  self.b(0x2C)  self.b(0x24)  self.b(imm)
                } _ -> {
                    self.b(0x41)  self.b(0x80)  self.b(0x04)  self.b(0x24)  self.b(imm)
                } }
            }
            offset >= 0 - 128 and offset < 128 -> {
                if { is_sub -> {
                    self.b(0x41)  self.b(0x80)  self.b(0x6C)  self.b(0x24)  self.b(offset & 0xFF)  self.b(imm)
                } _ -> {
                    self.b(0x41)  self.b(0x80)  self.b(0x44)  self.b(0x24)  self.b(offset & 0xFF)  self.b(imm)
                } }
            }
            _ -> {
                if { is_sub -> {
                    self.b(0x41)  self.b(0x80)  self.b(0xAC)  self.b(0x24)
                } _ -> {
                    self.b(0x41)  self.b(0x80)  self.b(0x84)  self.b(0x24)
                } }
                self.emit_le32(offset)
                self.b(imm)
            }
        }
    }

    mut fn emit_set_cell(self, int offset, int value) {
        int imm = norm_u8(value)
        if {
            offset == 0 -> {
                self.b(0x41)  self.b(0xC6)  self.b(0x04)  self.b(0x24)  self.b(imm)
            }
            offset >= 0 - 128 and offset < 128 -> {
                self.b(0x41)  self.b(0xC6)  self.b(0x44)  self.b(0x24)  self.b(offset & 0xFF)  self.b(imm)
            }
            _ -> {
                self.b(0x41)  self.b(0xC6)  self.b(0x84)  self.b(0x24)
                self.emit_le32(offset)
                self.b(imm)
            }
        }
    }

    mut fn emit_mul_add_cell(self, int offset, int factor) {
        int f = norm_delta(factor)
        if { f == 0 -> { return } _ -> {} }

        self.b(0x41)  self.b(0x0F)  self.b(0xB6)  self.b(0x04)  self.b(0x24)

        if {
            f == 1 -> {
                self.emit_add_al_cell(offset, false)
                return
            }
            f == 0 - 1 -> {
                self.emit_add_al_cell(offset, true)
                return
            }
            _ -> {}
        }

        // imul eax, eax, imm32
        self.b(0x69)  self.b(0xC0)
        self.emit_le32(f)
        self.emit_add_al_cell(offset, false)
    }

    fn finish(self) -> byte[] {
        return self.data[0:self.pos - 1]
    }
}

// ---- ELF constants ----
int BASE_VADDR   = 0x400000
int BSS_VADDR    = 0x800000
int OUT_BUF_VADDR = BSS_VADDR + 30000
int IN_BUF_VADDR  = OUT_BUF_VADDR + 4096
int BSS_SIZE = 30000 + 4096 + 4096
int NUM_PHDRS    = 2
int HEADERS_SIZE = 176

// ---- x86-64 code emitter ----
// Uses plain mut int[] + mut int for loop stack instead of struct
fn emit_code(Op[] ops) -> byte[] {
    int capacity = ops.len * 48 + 1024
    mut CodeBuf code = CodeBuf.new(capacity)

    // Pre-allocate loop stack as plain array + top index
    // First find max nesting depth
    mut int max_depth = 0
    mut int cur_depth = 0
    for i in ops {
        if ops[i] {
            Op.LoopStart -> {
                cur_depth = cur_depth + 1
                if { cur_depth > max_depth -> { max_depth = cur_depth } _ -> {} }
            }
            Op.LoopEnd -> { cur_depth = cur_depth - 1 }
            _ -> {}
        }
    }

    mut int[] lstack = []
    mut int li = 0
    while li < max_depth + 4 {
        lstack = lstack <> [0]
        li = li + 1
    }
    mut int ltop = 0

    // Preamble
    // r12 = tape ptr
    code.b(0x49)  code.b(0xBC)
    code.emit_le64(BSS_VADDR)
    // r13/r15 = out buffer base/current, ebx = out count
    code.b(0x49)  code.b(0xBD)
    code.emit_le64(OUT_BUF_VADDR)
    code.b(0x4D)  code.b(0x89)  code.b(0xEF)
    code.b(0x31)  code.b(0xDB)
    // r10/r14 = in buffer base/current, r8d = in remaining bytes
    code.b(0x49)  code.b(0xBA)
    code.emit_le64(IN_BUF_VADDR)
    code.b(0x4D)  code.b(0x89)  code.b(0xD6)
    code.b(0x45)  code.b(0x31)  code.b(0xC0)

    for i in ops {
        Op op = ops[i]

        if op {
            Op.MovePtr(n) -> {
                code.emit_move_ptr(n)
            }

            Op.AddVal(n) -> {
                code.emit_add_cell(0, n)
            }

            Op.AddAt(off, n) -> {
                code.emit_add_cell(off, n)
            }

            Op.MulAdd(off, factor) -> {
                code.emit_mul_add_cell(off, factor)
            }

            Op.Scan(step) -> {
                code.emit_cmp_cell_zero()
                int jz_pos = code.pos
                code.b(0x0F)  code.b(0x84)
                code.b(0x00)  code.b(0x00)  code.b(0x00)  code.b(0x00)

                int body_pos = code.pos
                code.emit_move_ptr(step)

                code.emit_cmp_cell_zero()
                code.emit_jnz_back(body_pos)

                int done_pos = code.pos
                int fwd_offset = done_pos - (jz_pos + 6)
                code.patch_le32(jz_pos + 2, fwd_offset)
            }

            Op.SetZero -> {
                code.emit_set_cell(0, 0)
            }

            Op.SetAt(off, val) -> {
                code.emit_set_cell(off, val)
            }

            Op.Output -> {
                code.emit_output_at(0)
            }

            Op.OutputAt(off) -> {
                code.emit_output_at(off)
            }

            Op.Accept -> {
                code.emit_accept_at(0)
            }

            Op.AcceptAt(off) -> {
                code.emit_accept_at(off)
            }

            Op.LoopStart -> {
                code.emit_cmp_cell_zero()
                lstack[ltop] = code.pos
                ltop = ltop + 1
                code.b(0x0F)  code.b(0x84)
                code.b(0x00)  code.b(0x00)  code.b(0x00)  code.b(0x00)
            }

            Op.LoopEnd -> {
                if { ltop == 0 -> {
                    io.eprintln("error: unmatched ']' in codegen at op {str(i)}")
                    os.exit(1)
                } _ -> {} }

                // Pop
                ltop = ltop - 1
                int open_pos = lstack[ltop]
                int target_back = open_pos + 6
                code.emit_cmp_cell_zero()
                code.emit_jnz_back(target_back)

                // Patch [ forward jump to here
                int fwd_target = code.pos
                int fwd_offset = fwd_target - (open_pos + 6)
                code.patch_le32(open_pos + 2, fwd_offset)
            }

            _ -> {}
        }
    }

    if { ltop != 0 -> {
        io.eprintln("error: {str(ltop)} unmatched '[' in codegen")
        os.exit(1)
    } _ -> {} }

    code.emit_flush_out_if_pending()

    // Epilogue: sys_exit(0)
    code.b(0xB8)  code.b(0x3C)  code.b(0x00)  code.b(0x00)  code.b(0x00)
    code.b(0x31)  code.b(0xFF)
    code.b(0x0F)  code.b(0x05)

    return code.finish()
}

// ---- ELF helpers ----
fn le16(int val) -> byte[] {
    return [byte(val & 0xFF), byte((val >> 8) & 0xFF)]
}

fn le32(int val) -> byte[] {
    return [
        byte(val & 0xFF), byte((val >> 8) & 0xFF),
        byte((val >> 16) & 0xFF), byte((val >> 24) & 0xFF)
    ]
}

fn le64(int val) -> byte[] {
    return [
        byte(val & 0xFF), byte((val >> 8) & 0xFF),
        byte((val >> 16) & 0xFF), byte((val >> 24) & 0xFF),
        byte((val >> 32) & 0xFF), byte((val >> 40) & 0xFF),
        byte((val >> 48) & 0xFF), byte((val >> 56) & 0xFF)
    ]
}

fn build_elf_header(int entry_vaddr, int phdr_count) -> byte[] {
    mut byte[] h = []
    h = h <> [
        byte(0x7F), byte(0x45), byte(0x4C), byte(0x46),
        byte(2), byte(1), byte(1), byte(0),
        byte(0), byte(0), byte(0), byte(0),
        byte(0), byte(0), byte(0), byte(0)
    ]
    h = h <> le16(2)
    h = h <> le16(0x3E)
    h = h <> le32(1)
    h = h <> le64(entry_vaddr)
    h = h <> le64(64)
    h = h <> le64(0)
    h = h <> le32(0)
    h = h <> le16(64)
    h = h <> le16(56)
    h = h <> le16(phdr_count)
    h = h <> le16(0)
    h = h <> le16(0)
    h = h <> le16(0)
    return h
}

fn build_phdr(int p_type, int p_flags, int p_offset, int p_vaddr, int p_filesz, int p_memsz, int p_align) -> byte[] {
    mut byte[] p = []
    p = p <> le32(p_type)
    p = p <> le32(p_flags)
    p = p <> le64(p_offset)
    p = p <> le64(p_vaddr)
    p = p <> le64(p_vaddr)
    p = p <> le64(p_filesz)
    p = p <> le64(p_memsz)
    p = p <> le64(p_align)
    return p
}

fn build_elf(byte[] code) -> byte[] {
    int code_offset = HEADERS_SIZE
    int code_vaddr = BASE_VADDR + code_offset
    int total_file_size = HEADERS_SIZE + code.len

    byte[] elf_hdr = build_elf_header(code_vaddr, NUM_PHDRS)
    byte[] phdr_code = build_phdr(1, 5, 0, BASE_VADDR, total_file_size, total_file_size, 0x200000)
    byte[] phdr_bss = build_phdr(1, 6, 0, BSS_VADDR, 0, BSS_SIZE, 0x200000)

    return elf_hdr <> phdr_code <> phdr_bss <> code
}

// ---- File I/O ----
fn read_file_bytes(str path) -> (byte[], error) {
    int exists = io.exists(path)
    if { exists == 0 -> { return ([], error("file not found: " <> path)) } _ -> {} }

    io.FileInfo info = io.stat(path)
    int fd = io.open(path, io.O_RDONLY, 0)
    if { fd < 0 -> { return ([], error("failed to open: " <> path)) } _ -> {} }

    byte[] buf = io.buffer(info.size)
    io.read(fd, buf, 0, info.size)
    io.close(fd)
    return (buf, none)
}

fn write_binary(str path, byte[] data) -> error {
    int fd = io.open(path, io.O_WRONLY + io.O_CREAT, 493)
    if { fd < 0 -> { return error("failed to create output: " <> path) } _ -> {} }

    int n = io.write(fd, data, 0, data.len)
    io.close(fd)

    if { n != data.len -> {
        return error("short write: {str(n)} of {str(data.len)} bytes")
    } _ -> {} }
    return none
}

// ---- Stats ----
fn count_ops(Op[] ops) -> (int, int, int, int, int, int, int, int) {
    mut int moves = 0
    mut int adds = 0
    mut int muls = 0
    mut int scans = 0
    mut int ios = 0
    mut int zeroes = 0
    mut int sets = 0
    mut int loops = 0
    for i in ops {
        if ops[i] {
            Op.MovePtr(_)   -> { moves = moves + 1 }
            Op.AddVal(_)    -> { adds = adds + 1 }
            Op.AddAt(_, _)  -> { adds = adds + 1 }
            Op.MulAdd(_, _) -> { muls = muls + 1 }
            Op.Scan(_)      -> { scans = scans + 1 }
            Op.Output       -> { ios = ios + 1 }
            Op.OutputAt(_)  -> { ios = ios + 1 }
            Op.Accept       -> { ios = ios + 1 }
            Op.AcceptAt(_)  -> { ios = ios + 1 }
            Op.SetZero      -> { zeroes = zeroes + 1 }
            Op.SetAt(_, v) -> {
                if { v == 0 -> { zeroes = zeroes + 1 } _ -> { sets = sets + 1 } }
            }
            Op.LoopStart    -> { loops = loops + 1 }
            _               -> {}
        }
    }
    return (moves, adds, muls, scans, ios, zeroes, sets, loops)
}

// ---- Main ----
fn main() {
    mut cli.App app = cli.App.new("bfcc", "0.0.1")
    app.description = "Brainf*ck to ELF64 native compiler (x86-64, Linux)"
    app.add_arg(cli.required_arg("file", "Path to .bf/.b source file"))
    app.add_flag(cli.flag("output", "o", "Output binary path (default: a.out)"))

    cli.Result r = app.parse()

    if {
        r.help -> {
            cli.print_help(app)
            return
        }
        r.version -> {
            io.println("bfcc v0.0.1")
            return
        }
        not r.ok -> {
            io.eprintln("error: {r.err_msg}")
            os.exit(1)
        }
        r.args.len == 0 -> {
            cli.print_help(app)
            os.exit(1)
        }
        _ -> {}
    }

    str file_path = r.args[0]

    mut str out_path = path.stem(file_path) <> ".out"
    str? opt_out = cli.get(r, "output")
    if { opt_out != none -> { out_path = str(opt_out) } _ -> {} }

    // 1. Read
    byte[] raw, error read_err = read_file_bytes(file_path)
    if { read_err != none -> {
        io.eprintln("error: {str(read_err)}")
        os.exit(1)
    } _ -> {} }

    // 2. Strip
    byte[] src = strip_source(raw)
    io.println("[parse]    {str(src.len)} bf ops from '{file_path}' ({str(raw.len)} bytes)")

    // 3. Validate source brackets
    error bracket_err = validate_brackets(src)
    if { bracket_err != none -> {
        io.eprintln("error: {str(bracket_err)}")
        os.exit(1)
    } _ -> {} }

    // 4. Optimize
    Op[] ops = optimize(src)

    int moves, int adds, int muls, int scans, int ios, int zeroes, int sets, int loops = count_ops(ops)
    io.println("[optimize] {str(ops.len)} ir ops (compressed {str(src.len - ops.len)} | {str(zeroes)} clear, {str(sets)} set)")
    io.println("           {str(moves)} ptr, {str(adds)} val, {str(muls)} mul, {str(scans)} scan, {str(ios)} i/o, {str(loops)} loops")

    // 5. Codegen
    byte[] code = emit_code(ops)
    io.println("[codegen]  {str(code.len)} bytes x86-64")

    // 6. Link
    byte[] elf = build_elf(code)
    io.println("[link]     {str(elf.len)} bytes ELF64")

    // 7. Write
    error write_err = write_binary(out_path, elf)
    if { write_err != none -> {
        io.eprintln("error: {str(write_err)}")
        os.exit(1)
    } _ -> {} }

    io.println("[done]     {out_path}")
    io.println("           {str(src.len)} bf -> {str(ops.len)} ir -> {str(code.len)} bytes machine code")
}

main()
