//! Streaming input stream decoder.
//!
//! Two ways in, one visitor:
//!
//! * `decode` — the **fast contiguous path**. Hand it a complete message and it
//!   advances a cursor over the buffer, decoding every field with no copies;
//!   a string/blob payload is passed through the callback as a single slice out
//!   of your own buffer. This is the 90 % case on a server and the speed
//!   showcase. It is **not** a view: like every delivered value it is valid only
//!   until the callback returns, exactly as on the streaming path — the one-shot
//!   entry point buys no longer lifetime (CORELIB_PLAN §6.7.1).
//! * `IStream` — the **streaming path** (ARCHITECTURE §5.2). Feed it bytes in
//!   arbitrarily small chunks with `feed`; a single field header or payload may
//!   be split across any number of `feed` calls and the decoder
//!   suspends/resumes at any byte boundary. When the whole message is fed in
//!   one call it takes the same zero-copy fast path internally; only the few
//!   bytes of a small item that genuinely straddles a chunk boundary are ever
//!   copied (into a fixed carry buffer — the decoder never allocates).
//!
//! Both drive the same **visitor**: any pointer to a struct implementing the
//! callbacks it cares about. Dispatch is comptime duck typing — monomorphized,
//! no vtable — and a missing method is a no-op, so unhandled fields are skipped
//! automatically. `sequenceBegin` is the one declaration that also decides
//! **descent**: a visitor that declares it is told which scope was entered and
//! receives that scope's children; a visitor that does not could not tell a
//! child's id apart from an enclosing field's — every sequence opens a fresh id
//! namespace — so the decoder consumes and discards the **whole sub-sequence**
//! on its behalf, `sequenceEnd` included:
//!
//! ```zig
//! const Sink = struct {
//!     total: u64 = 0,
//!     pub fn unsigned(self: *@This(), id: sofab.Id, v: u64) void { ... }
//!     pub fn signed(self: *@This(), id: sofab.Id, v: i64) void { ... }
//!     pub fn fp32(self: *@This(), id: sofab.Id, v: f32) void { ... }
//!     pub fn fp64(self: *@This(), id: sofab.Id, v: f64) void { ... }
//!     // The next elements of a float array, as their little-endian wire bytes.
//!     // A visitor that declares `fp32Run` gets every element of an fp32 array
//!     // here and none through `fp32`; likewise `fp64Run`. One call carries all
//!     // whole elements the chunk holds, never zero, so a contiguous message
//!     // delivers an array in one call. `FixedArray.pushRun` and
//!     // `arrays.putRun` store a run. Without the declaration the elements
//!     // arrive one by one through `fp32` / `fp64`.
//!     pub fn fp32Run(self: *@This(), id: sofab.Id, run: []const [4]u8) void { ... }
//!     pub fn fp64Run(self: *@This(), id: sofab.Id, run: []const [8]u8) void { ... }
//!     // Announced once per fixlen field (string/blob/fp32/fp64) after its
//!     // length word is read and validated and before any payload byte —
//!     // `total == 0` included, and exactly once however the input is chunked.
//!     // `subtype` is the *arrived* fixlen kind. Unlike
//!     // the other callbacks it may fail: raising rejects the field — INVALID
//!     // for a schema `maxlen`, `error.LimitExceeded` for a receiver cap
//!     // (§6.3) — which is how such a bound is latched at the length word
//!     // regardless of where a chunk boundary falls. Either verdict is
//!     // terminal for the decoder. Optional, like every callback.
//!     pub fn fixlenBegin(self: *@This(), id: sofab.Id, subtype: sofab.FixlenType, total: usize) sofab.Error!void { ... }
//!     // string/blob chunks: `total` is the field length, `offset` the chunk
//!     // position; a contiguous decode delivers one whole-payload chunk.
//!     pub fn string(self: *@This(), id: sofab.Id, total: usize, offset: usize, chunk: []const u8) void { ... }
//!     pub fn blob(self: *@This(), id: sofab.Id, total: usize, offset: usize, chunk: []const u8) void { ... }
//!     // `kind` names the element category — for a fixlen array its *subtype*
//!     // (`.fp32` / `.fp64`), reported once the `fixlen_word` has been read.
//!     // Announced at the **count word**, before the first element, and — like
//!     // `fixlenBegin` — it may be declared fallible: return `sofab.Error!void`
//!     // and raising rejects the field there, `error.LimitExceeded` for a
//!     // receiver cap on the count (§6.2.1), which is terminal for the decoder
//!     // (§6.3). Declaring it `void` keeps the infallible form; the decoder
//!     // picks between the two at comptime, so neither costs the other
//!     // anything.
//!     pub fn arrayBegin(self: *@This(), id: sofab.Id, kind: sofab.ArrayKind, count: usize) void { ... }
//!     // Declaring `sequenceBegin` is what opts a visitor into nested scopes:
//!     // without it, every sub-sequence is skipped whole (children and
//!     // `sequenceEnd` alike) — with it, the visitor owns the scope bookkeeping.
//!     pub fn sequenceBegin(self: *@This(), id: sofab.Id) void { ... }
//!     pub fn sequenceEnd(self: *@This()) void { ... }
//! };
//! ```

const std = @import("std");
const types = @import("types.zig");
const varint = @import("varint.zig");
const wire_floats = @import("wire_floats.zig");

const Error = types.Error;
const Id = types.Id;
const Unsigned = types.Unsigned;
const Signed = types.Signed;
const FixlenType = types.FixlenType;
const ArrayKind = types.ArrayKind;

/// Upper bound for the bytes of a single small wire item (field header +
/// length/count words + a partial fixed-width payload) that can straddle a
/// chunk boundary. Anything larger — string/blob payloads, array elements — is
/// streamed via `Resume`, never buffered.
const CARRY_CAP = 64;

/// Element count from which an integer array is worth handing to the bulk
/// decoder (`intArrayRun`) rather than decoding inline in the tail loop.
const BULK_MIN_ELEMS = 8;

/// What the decoder was in the middle of when the previous chunk ran out.
///
/// Small items (a split varint or float) are not represented here — they are
/// carried as raw bytes and re-parsed; this union captures only the
/// coarse-grained "I am partway through a long thing" states whose progress
/// must survive across chunks without re-delivery.
const Resume = union(enum) {
    none,
    /// Mid string/blob payload (delivered incrementally).
    payload: struct { id: Id, is_blob: bool, total: usize, remaining: usize },
    /// Mid integer array: `remaining` elements still to read.
    array_int: struct { id: Id, signed: bool, remaining: usize },
    /// Mid fixlen (float) array: `remaining` elements of 4/8 bytes each.
    array_fix: struct { id: Id, fp64: bool, remaining: usize },
};

/// The decode outcome at the point the caller has run out of input — the three
/// distinct outcomes of MESSAGE_SPEC §7 / CORELIB_PLAN §5.2.
///
/// `feed` and `decode` return only the two non-error outcomes: a refusal is
/// raised eagerly — `error.InvalidMessage` for malformed bytes, whatever code a
/// visitor callback raises for a receiver-side one — while `feed`/`parse` is
/// still consuming them, which is how Zig spells a rejection. That return value
/// is the **only** place the outcome is published: there is no second, read-only
/// accessor beside it that could answer differently (§5.3.1, "every additional
/// surface is a second implementation of every rule in this document").
pub const Status = enum {
    /// The bytes fed so far end exactly at a field boundary — a valid whole
    /// message (COMPLETE).
    complete,
    /// A field is half-read, a long payload/array is still in progress, or a
    /// sequence is still open — more bytes could complete the message
    /// (INCOMPLETE). This is **never** an error: the caller owns end-of-input
    /// and decides, from its own framing, whether a trailing `.incomplete` is a
    /// truncation failure or simply a short read.
    incomplete,
    /// The bytes consumed so far are malformed regardless of what follows
    /// (INVALID) — terminal: no continuation can clear it, only `IStream.reset`.
    ///
    /// **This library never returns it.** It is the name of §5.2.1's third
    /// outcome, kept for callers that have to map the rejection back onto the
    /// three-outcome vocabulary — generated code, a differential harness — after
    /// catching it. `feed`/`decode` report the outcome itself on the error
    /// channel, as `error.InvalidMessage`: §6.3 pairs the two ("`INVALID`
    /// corresponds to `InvalidMessage`"), and an `Error!Status` whose error set
    /// already carries the code has no second way to say it.
    invalid,
};

/// Streaming Sofab decoder. Reusable across messages via `reset`. Owns no
/// heap memory — all state lives inline in the struct.
pub const IStream = struct {
    /// Bytes of an item that straddled a chunk boundary, carried to the next
    /// `feed`. Only ever holds a partial small item (header / varint / float);
    /// large payloads are streamed, not buffered.
    carry: [CARRY_CAP]u8 = undefined,
    carry_len: usize = 0,
    state: Resume = .none,
    /// Nested sequence depth, for balanced start/end validation.
    depth: u32 = 0,
    /// Latched terminal verdict: the code a refusal ended the decode with, or
    /// `null` while the decode is still running. §5.2 calls INVALID **terminal**
    /// ("can more bytes change it? — no") and §6.3 says the same of a
    /// receiver-side `LimitExceeded` ("a **terminal**, receiver-local **policy**
    /// rejection"), so both are recorded here: once a refusal has stopped the
    /// parse, the decoder must not resynchronize on whatever follows the refused
    /// construct. `reset` clears it.
    terminal: ?Error = null,

    /// Create a fresh decoder ready to accept a new message.
    pub fn init() IStream {
        return .{};
    }

    /// Whether visitor type `V` can **descend** into a nested sequence: it
    /// declares `sequenceBegin`, the callback that names the scope being
    /// entered. That declaration is the opt-in — nothing else in a duck-typed
    /// visitor can express it, since `sequenceBegin` is the only callback that
    /// carries the scope's id.
    fn canDescend(comptime V: type) bool {
        return @hasDecl(V, "sequenceBegin");
    }

    /// True while the decoder is inside a sub-sequence the visitor cannot
    /// descend into, i.e. while the whole sub-sequence is being **skipped**
    /// (§5.2: "the field's remaining bytes, *or the entire sub-sequence*, are
    /// consumed and discarded automatically").
    ///
    /// Each sequence opens a fresh id namespace (§3), so a child's id says
    /// nothing about the enclosing scope: handing a child field to a visitor
    /// that was never told the scope was entered would bind it to whatever
    /// unrelated enclosing field shares its id — a silently wrong value. So a
    /// visitor that declares no `sequenceBegin` gets nothing from inside a
    /// sequence, not even the matching `sequenceEnd`.
    ///
    /// Skipping suppresses **delivery only**: the bytes are parsed exactly as
    /// before, so `MAX_DEPTH`, every INVALID condition and the resync onto the
    /// field after the scope are untouched. For a descending visitor the whole
    /// test folds to `false` at comptime — no state, no branch, no cost.
    inline fn skipping(self: *const IStream, comptime V: type) bool {
        if (comptime canDescend(V)) return false;
        return self.depth > 0;
    }

    /// Reset to the initial state so the decoder can be reused for a new
    /// message.
    ///
    /// This is also the **only** way out of a latched terminal verdict (§5.2,
    /// §6.3): a decoder that has refused its input keeps refusing — every
    /// further `feed` raises the very code it raised the first time,
    /// `error.InvalidMessage` for malformed bytes and whatever a visitor
    /// callback raised for a receiver-side refusal — until it is reset. One
    /// `reset` clears whichever verdict was latched.
    pub fn reset(self: *IStream) void {
        self.* = .{};
    }

    /// Feed a chunk of encoded bytes, pushing decoded fields to `visitor` (a
    /// pointer to any struct implementing the callbacks it cares about).
    ///
    /// Returns the decode `Status` reached after consuming the chunk —
    /// `.complete` if the bytes so far end at a field boundary, `.incomplete`
    /// if an item is still in progress (the plan's `feed(chunk)→status` shape,
    /// so no separate finalization call is needed). Malformed input is rejected
    /// eagerly with `error.InvalidMessage`. Decoding can continue across any
    /// number of `feed` calls; the decoder keeps all state internally and
    /// suspends/resumes at any byte boundary.
    ///
    /// **This call is the whole answer.** There is no separate status accessor
    /// to re-query afterwards: the outcome §5.2.4 calls "the answer" is what
    /// `feed` returns and what it raises, and a caller that wants it again keeps
    /// the value (or feeds an empty chunk, which is the same call). A second
    /// surface reporting the same fact is a second implementation of it (§5.3.1)
    /// — and this decoder shipped exactly that drift: a `status` accessor
    /// answering `.complete` about a field `feed` had just refused.
    ///
    /// A refusal is **terminal for this decoder** — `error.InvalidMessage`
    /// (§5.2, "can more bytes change it? — no") and a receiver-side
    /// `error.LimitExceeded` raised by a visitor callback alike (§6.3: "a
    /// **terminal**, receiver-local **policy** rejection", which "terminates a
    /// decode on *well-formed* input"). Once a `feed` has reported one, every
    /// further `feed` reports that same code again — a whole valid message, an
    /// empty end-of-input probe and a truncated prefix alike — rather than
    /// resynchronizing on the bytes that follow the refused construct. Without that latch
    /// the verdict would depend on where the chunk boundaries fell, which
    /// MESSAGE_SPEC §7.2 item 4 forbids: the same bytes must decode to the same
    /// outcome fed whole or one byte at a time. `reset` clears the latch and
    /// readies the decoder for a new message.
    pub fn feed(self: *IStream, chunk: []const u8, visitor: anytype) Error!Status {
        if (self.terminal) |latched| return latched;
        // The two calls that can fail each latch the terminal verdict, including
        // that of a visitor callback that rejects a field. Latching there rather
        // than around the whole body keeps the success path free of a second
        // error check per `feed`.

        // Finish a small item carried from the previous chunk, then parse the
        // rest of this chunk in place. A carry is the exception — most feeds
        // start on an item boundary — so the stitch lives out of line.
        const input = if (self.carry_len == 0)
            chunk
        else
            (self.stitchCarry(chunk, visitor) catch |e| {
                self.latch(e);
                return e;
            }) orelse return self.boundaryStatus();

        // Fast path: parse straight from the caller's slice, no copy.
        const consumed = self.parse(input, visitor) catch |e| {
            self.latch(e);
            return e;
        };
        if (consumed < input.len) {
            const rest = input[consumed..];
            @memcpy(self.carry[0..rest.len], rest);
            self.carry_len = rest.len;
        }
        return self.boundaryStatus();
    }

    /// Stitch `chunk` onto the carried prefix of an item that straddled the
    /// previous chunk boundary and parse it, returning the bytes of `chunk` that
    /// are still unparsed — or `null` when the chunk ran out with the item still
    /// incomplete.
    ///
    /// The stitch is over as soon as the carried *item* is: whatever the parse
    /// leaves unconsumed is then a suffix of the bytes just copied from this
    /// chunk, so it is handed back and parsed in place. Copying it on instead
    /// would drag the whole rest of the chunk through `carry` a window at a
    /// time — two copies per window, and every bulk path (`intArrayRun`'s
    /// headroom, a payload's single-slice delivery) cut down to what fits in
    /// `CARRY_CAP`: decoding a 1000-element `u64` array in 4 KiB chunks cost
    /// 65 % more instructions than decoding the same message whole.
    noinline fn stitchCarry(self: *IStream, chunk: []const u8, visitor: anytype) Error!?[]const u8 {
        @branchHint(.cold);
        var input = chunk;
        while (self.carry_len > 0 and input.len > 0) {
            const carried = self.carry_len;
            const n = @min(CARRY_CAP - carried, input.len);
            if (n == 0) return error.InvalidMessage; // cannot happen: items are < CARRY_CAP
            @memcpy(self.carry[carried..][0..n], input[0..n]);
            self.carry_len = carried + n;
            const consumed = try self.parse(self.carry[0..self.carry_len], visitor);
            if (consumed >= carried) {
                // The carried item is complete — nothing shorter can be, since
                // the previous `feed` already established that those `carried`
                // bytes alone parse to nothing. Everything still unconsumed
                // therefore came from `input`: rewind to it, carry empty.
                self.carry_len = 0;
                return input[consumed - carried ..];
            }
            // Still mid-item: keep the unconsumed prefix and take more bytes.
            // `consumed > 0` is unreachable here for the same reason, but
            // dropping the consumed bytes costs nothing and keeps the carry
            // well-formed whatever a future parse chooses to consume.
            if (consumed > 0) {
                std.mem.copyForwards(
                    u8,
                    self.carry[0 .. self.carry_len - consumed],
                    self.carry[consumed..self.carry_len],
                );
                self.carry_len -= consumed;
            }
            input = input[n..];
        }
        // Either the chunk is exhausted with the item still incomplete (carry
        // kept for the next feed), or the chunk was empty to begin with.
        return if (self.carry_len > 0) null else input;
    }

    /// Record the terminal verdict a refusal ended the decode with, so every
    /// later `feed` repeats it.
    ///
    /// **Every** error out of `feed`/`parse` latches, because every one of them
    /// abandons the parse mid-message: `parse`'s cursor is a local that the
    /// raise discards, so the bytes this chunk consumed are never recorded and a
    /// further `feed` would re-enter header parsing at a position the stream no
    /// longer has — handing the refused field's own payload to the visitor as
    /// fields the sender never wrote. `error.InvalidMessage` is terminal per
    /// §5.2; a receiver-side `error.LimitExceeded` raised by a visitor callback
    /// (§6.2.1) is terminal per §6.3, which calls it "a **terminal**,
    /// receiver-local **policy** rejection" that "terminates a decode" on
    /// well-formed bytes. Latching the code rather than a flag is what keeps the
    /// two apart afterwards, as §6.3 requires: the policy rejection is
    /// re-reported as `LimitExceeded`, never as `InvalidMessage`.
    fn latch(self: *IStream, e: Error) void {
        @branchHint(.cold);
        self.terminal = e;
    }

    /// The outcome for the bytes consumed so far, at a point where no verdict
    /// has been latched (MESSAGE_SPEC §7): `.incomplete` when a field is
    /// half-read (`carry_len != 0`), a long payload/array is still in progress
    /// (`state != .none`) or a sequence is still open (`depth != 0`), and
    /// `.complete` when the bytes end exactly at a field boundary. The caller —
    /// which owns end-of-input — decides from its own framing whether a trailing
    /// `.incomplete` is a truncation error or simply a short read (§5.2.4).
    ///
    /// Private, and reached only on the way out of `feed`: a latched verdict
    /// never gets here, because `feed` re-raises it before parsing anything. It
    /// computes the answer; `feed` publishes it. There is deliberately no
    /// public accessor over it and no `finish()`/`finalize()` — the plan's
    /// streaming contract (§5, §6.1) surfaces the outcome through
    /// `feed(chunk)→status`, with no second way to ask.
    fn boundaryStatus(self: *const IStream) Status {
        return if (self.carry_len != 0 or self.state != .none or self.depth != 0)
            .incomplete
        else
            .complete;
    }

    /// Parse as many complete fields as possible from `buf`, returning the
    /// number of bytes fully consumed. Whatever follows the returned offset is
    /// an incomplete small item the caller must carry to the next chunk. Long
    /// payloads (string/blob) and array progress are committed via
    /// `self.state`, so they are never re-delivered.
    fn parse(self: *IStream, buf: []const u8, visitor: anytype) Error!usize {
        const V = std.meta.Child(@TypeOf(visitor));
        var pos: usize = 0;
        // The resume check is the *outer* loop and the field loop is nested
        // inside it, so an ordinary scalar field never re-tests `self.state`:
        // it is only reachable on entry to `parse` and after a field that
        // actually starts a long item (a payload or an array). Each arm below
        // either returns — still hungry — or finishes, sets `.none`, and falls
        // through to the field loop.
        resume_loop: while (true) {
            // 1) Finish anything left in progress from a previous chunk.
            switch (self.state) {
                .none => {},
                .payload => {
                    pos = self.deliverPayload(buf, pos, visitor);
                    if (self.state == .payload) return pos; // still hungry
                },
                .array_int => |st| {
                    // Bulk run first, in its own function (see `intArrayRun`),
                    // then the tail — the last few elements of the chunk, any
                    // of which may be cut short by the end of the input.
                    // The bulk path exists to amortize its constant hoisting
                    // over many elements; below a handful its call setup costs
                    // more than it saves, so a short array goes straight to the
                    // tail loop.
                    //
                    // The depth cannot change inside an array, so whether this
                    // array sits in a skipped scope is decided once for the
                    // whole run (comptime `true` for a descending visitor).
                    const emit = !self.skipping(V);
                    var rem = st.remaining;
                    if (emit and rem >= BULK_MIN_ELEMS) {
                        rem = if (st.signed)
                            try intArrayRun(buf, &pos, rem, st.id, true, visitor)
                        else
                            try intArrayRun(buf, &pos, rem, st.id, false, visitor);
                    }
                    while (rem > 0) {
                        const elem_start = pos;
                        if (try varint.readVarint(buf, &pos)) |val| {
                            if (emit) {
                                if (st.signed) {
                                    if (comptime @hasDecl(V, "signed"))
                                        visitor.signed(st.id, varint.zigzagDecode(val));
                                } else {
                                    if (comptime @hasDecl(V, "unsigned"))
                                        visitor.unsigned(st.id, val);
                                }
                            }
                            rem -= 1;
                        } else {
                            self.state = .{ .array_int = .{
                                .id = st.id,
                                .signed = st.signed,
                                .remaining = rem,
                            } };
                            return elem_start;
                        }
                    }
                    self.state = .none;
                },
                .array_fix => |st| {
                    self.state = .none;
                    pos = self.floatArray(buf, pos, st.fp64, st.id, st.remaining, visitor);
                    if (self.state != .none) return pos; // still hungry
                },
            }

            // 2) Field loop: read and dispatch fields back to back. Only a
            // field that starts a long item breaks out to the resume check.
            while (true) {
                if (pos >= buf.len) return pos;
                const field_start = pos;
                const header = (try varint.readVarint(buf, &pos)) orelse return field_start;
                const wire: u3 = @truncate(header);
                const id_raw = header >> 3;
                // §4.9/§6.2: `ID_MAX` binds the id of **every** field header
                // without exception — the value-bearing ones and the
                // sequence-end marker alike. That a sequence end's id is
                // discarded rather than used (§4.9) does not exempt it; the
                // ceiling is stated over headers, not over headers whose id a
                // decoder happens to consult. One unconditional comparison,
                // ahead of the wire-type dispatch, so no per-wire-type
                // exception has to be carried through the decode path (F-0054).
                if (id_raw > types.ID_MAX) return Error.InvalidMessage;
                const id: Id = @intCast(id_raw);

                switch (wire) {
                    types.T_VARINT_UNSIGNED => {
                        const val = (try varint.readVarint(buf, &pos)) orelse return field_start;
                        if (comptime @hasDecl(V, "unsigned")) {
                            if (!self.skipping(V)) visitor.unsigned(id, val);
                        }
                    },
                    types.T_VARINT_SIGNED => {
                        const zz = (try varint.readVarint(buf, &pos)) orelse return field_start;
                        if (comptime @hasDecl(V, "signed")) {
                            if (!self.skipping(V)) visitor.signed(id, varint.zigzagDecode(zz));
                        }
                    },

                    types.T_FIXLEN => {
                        const word = (try varint.readVarint(buf, &pos)) orelse return field_start;
                        const subtype = try FixlenType.fromRaw(@truncate(word));
                        if (word >> 3 > types.FIXLEN_MAX) return Error.InvalidMessage;
                        const len: usize = @intCast(word >> 3);
                        // A float's width is decided here, at the `fixlen_word`,
                        // never deferred to the payload (§5.2): a wrong length is
                        // INVALID whether or not the payload arrived. The
                        // *availability* test has to come first too, because the
                        // float arm is the one fixlen shape that rewinds — it
                        // carries header + word + partial payload back to the
                        // next chunk rather than committing a resume state, so
                        // anything announced before it would be announced again
                        // when those bytes are re-parsed. Withholding the
                        // announcement until the whole payload is in hand keeps
                        // `fixlenBegin` at exactly one call per field regardless
                        // of where the chunk boundary falls (§7.2). Nothing is
                        // lost by waiting: a float's `total` is its subtype's
                        // fixed width, already validated, so no schema `maxlen`
                        // verdict depends on announcing it early — unlike
                        // string/blob, whose length is attacker-chosen and which
                        // commit `.payload` before returning.
                        if (subtype == .fp32 or subtype == .fp64) {
                            const want: usize = if (subtype == .fp64) 8 else 4;
                            if (len != want) return Error.InvalidMessage;
                            if (buf.len - pos < want) return field_start; // carry header+word+partial
                        }
                        // Announce the field at its length word — before any
                        // payload byte, `total == 0` included — so a visitor
                        // enforcing a schema `maxlen` can latch INVALID here
                        // even when the message ends exactly at the length word.
                        // Without it the verdict would degrade to INCOMPLETE for
                        // that truncation while the same bytes read whole are
                        // INVALID — a chunk-boundary-dependent outcome §6.4/§7.2
                        // forbid; INVALID must dominate INCOMPLETE (§5.2).
                        // Raising from the callback is what rejects the field.
                        // This mirrors `arrayBegin` for arrays one field kind
                        // over; `@hasDecl` keeps it free for a visitor that does
                        // not declare it (no vtable, no runtime branch).
                        // A field inside a skipped sub-sequence is not announced
                        // either: it binds to no destination, so no schema bound
                        // and no validation applies to it (§6.4, §7.1 — skipped
                        // fields are never validated).
                        if (comptime @hasDecl(V, "fixlenBegin")) {
                            if (!self.skipping(V)) try visitor.fixlenBegin(id, subtype, len);
                        }
                        switch (subtype) {
                            .fp32, .fp64 => {
                                // Width and availability were settled above, so
                                // the payload is here in full.
                                if (!self.skipping(V))
                                    emitFixlenValue(buf, pos, subtype == .fp64, id, visitor);
                                pos += len;
                            },
                            .string, .blob => {
                                const is_blob = subtype == .blob;
                                if (len <= buf.len - pos) {
                                    // The whole payload is in hand — every field
                                    // of a contiguous decode, and the empty one
                                    // (`len == 0`) either way. It goes out as a
                                    // single borrowed slice, and no resume state
                                    // is committed: writing `.payload` only to
                                    // clear it again is the union store the
                                    // common case does not need.
                                    if (!self.skipping(V)) {
                                        const payload = buf[pos..][0..len];
                                        if (is_blob) {
                                            if (comptime @hasDecl(V, "blob")) visitor.blob(id, len, 0, payload);
                                        } else {
                                            if (comptime @hasDecl(V, "string")) visitor.string(id, len, 0, payload);
                                        }
                                    }
                                    pos += len;
                                } else {
                                    // Straddles the end of the chunk: deliver
                                    // what is here and resume in the next feed.
                                    self.state = .{ .payload = .{
                                        .id = id,
                                        .is_blob = is_blob,
                                        .total = len,
                                        .remaining = len,
                                    } };
                                    return self.deliverPayload(buf, pos, visitor);
                                }
                            },
                        }
                    },

                    types.T_VARINTARRAY_UNSIGNED, types.T_VARINTARRAY_SIGNED => {
                        const count = (try varint.readVarint(buf, &pos)) orelse return field_start;
                        if (count > types.ARRAY_MAX) return Error.InvalidMessage;
                        const is_signed = wire == types.T_VARINTARRAY_SIGNED;
                        if (comptime @hasDecl(V, "arrayBegin")) {
                            if (!self.skipping(V))
                                try announceArray(visitor, id, if (is_signed) ArrayKind.signed else ArrayKind.unsigned, @intCast(count));
                        }
                        if (count > 0) {
                            self.state = .{ .array_int = .{
                                .id = id,
                                .signed = is_signed,
                                .remaining = @intCast(count),
                            } };
                            continue :resume_loop; // the elements are read there
                        }
                    },
                    types.T_FIXLENARRAY => {
                        const count = (try varint.readVarint(buf, &pos)) orelse return field_start;
                        if (count > types.ARRAY_MAX) return Error.InvalidMessage;
                        // A fixlen array **always** carries its `fixlen_word`, even
                        // when empty (count == 0) — this is what distinguishes an
                        // empty fp32 array from an empty fp64 array on the wire
                        // (§4.8).
                        const word = (try varint.readVarint(buf, &pos)) orelse return field_start;
                        const subtype = try FixlenType.fromRaw(@truncate(word));
                        if (word >> 3 > types.FIXLEN_MAX) return Error.InvalidMessage;
                        const elem_len: usize = @intCast(word >> 3);
                        // Only fixed-width float subtypes are valid in a fixlen
                        // array; string/blob must use a sequence instead.
                        const fp64 = switch (subtype) {
                            .fp32 => if (elem_len != 4) return Error.InvalidMessage else false,
                            .fp64 => if (elem_len != 8) return Error.InvalidMessage else true,
                            else => return Error.InvalidMessage,
                        };
                        // The hook fires only here — past the `fixlen_word` — and
                        // names the element subtype, so the receiver can decide
                        // whether this array is the declared field's value before
                        // applying any schema bound to `count` (§4.8 step 3).
                        if (comptime @hasDecl(V, "arrayBegin")) {
                            if (!self.skipping(V))
                                try announceArray(visitor, id, if (fp64) ArrayKind.fp64 else ArrayKind.fp32, @intCast(count));
                        }
                        pos = self.floatArray(buf, pos, fp64, id, @intCast(count), visitor);
                        if (self.state != .none) return pos;
                    },

                    types.T_SEQUENCE_START => {
                        // Reject nesting beyond MAX_DEPTH (255) rather than risk
                        // unbounded recursion / stack growth (§4.9, §6.2).
                        if (self.depth >= types.MAX_DEPTH) return Error.InvalidMessage;
                        self.depth += 1;
                        // A visitor with no `sequenceBegin` is not told the scope
                        // was entered, so from here `skipping` is true until the
                        // matching end and the whole sub-sequence is discarded.
                        if (comptime @hasDecl(V, "sequenceBegin")) visitor.sequenceBegin(id);
                    },
                    types.T_SEQUENCE_END => {
                        if (self.depth == 0) return Error.InvalidMessage;
                        // Delivered before the pop: the end marker belongs to the
                        // scope it closes, so a scope that was skipped does not
                        // report its end either.
                        if (comptime @hasDecl(V, "sequenceEnd")) {
                            if (!self.skipping(V)) visitor.sequenceEnd();
                        }
                        self.depth -= 1;
                    },
                }
            }
        }
    }

    /// Deliver the whole elements `buf` holds of a float array with `remaining`
    /// elements still to come, and return the new cursor position. If `buf` ends
    /// before the array does, `self.state` keeps what is left of it.
    inline fn floatArray(
        self: *IStream,
        buf: []const u8,
        pos: usize,
        fp64: bool,
        id: Id,
        remaining: usize,
        visitor: anytype,
    ) usize {
        const V = std.meta.Child(@TypeOf(visitor));
        const n = @min(remaining, if (fp64) (buf.len - pos) / 8 else (buf.len - pos) / 4);
        if (n > 0 and !self.skipping(V)) {
            if (fp64)
                emitFloatRun(f64, buf.ptr + pos, n, id, visitor)
            else
                emitFloatRun(f32, buf.ptr + pos, n, id, visitor);
        }
        if (n < remaining) self.state = .{ .array_fix = .{
            .id = id,
            .fp64 = fp64,
            .remaining = remaining - n,
        } };
        return pos + if (fp64) n * 8 else n * 4;
    }

    /// Deliver as much of an in-progress string/blob payload as `buf` holds,
    /// updating `self.state`. Returns the new cursor position.
    fn deliverPayload(self: *IStream, buf: []const u8, pos_in: usize, visitor: anytype) usize {
        const V = std.meta.Child(@TypeOf(visitor));
        var pos = pos_in;
        const st = self.state.payload;
        const avail = @min(buf.len - pos, st.remaining);
        if (avail > 0) {
            const offset = st.total - st.remaining;
            const chunk = buf[pos .. pos + avail];
            // A payload inside a skipped sub-sequence is walked, not delivered.
            if (!self.skipping(V)) {
                if (st.is_blob) {
                    if (comptime @hasDecl(V, "blob")) visitor.blob(st.id, st.total, offset, chunk);
                } else {
                    if (comptime @hasDecl(V, "string")) visitor.string(st.id, st.total, offset, chunk);
                }
            }
            pos += avail;
            const rem = st.remaining - avail;
            self.state = if (rem == 0) .none else .{ .payload = .{
                .id = st.id,
                .is_blob = st.is_blob,
                .total = st.total,
                .remaining = rem,
            } };
        }
        return pos;
    }
};

/// Decode the bulk of an integer array: elements from `buf[pos.*..]` for as
/// long as a maximum-length varint is guaranteed to be present, so no element
/// can straddle the end of the chunk and the SWAR decoder runs with no
/// per-element "is it all here?" bookkeeping. Returns the elements still
/// outstanding; `pos.*` is advanced past everything consumed.
///
/// **`noinline` on purpose.** The SWAR cascade needs five 64-bit mask
/// constants, and x86-64 has no 64-bit immediate AND — each one costs a
/// `movabs` unless it can live in a register across the loop. Inlined into
/// `parse`, whose register pressure is set by the whole field-dispatch switch,
/// they get rematerialized every single element. In a function of its own the
/// loop keeps them in registers and pays for them once per array. The call is
/// per array, not per element, so it costs nothing measurable.
///
/// `is_signed` is comptime so the ZigZag mapping and the visitor dispatch stay
/// off the per-element path.
noinline fn intArrayRun(
    buf: []const u8,
    pos: *usize,
    remaining: usize,
    id: Id,
    comptime is_signed: bool,
    visitor: anytype,
) Error!usize {
    const V = std.meta.Child(@TypeOf(visitor));
    // Exclusive cursor limit for the headroom guarantee — 0 when the chunk is
    // too short to give any element the full `MAX_VARINT_LEN` bytes.
    const fast_end: usize = if (buf.len >= varint.MAX_VARINT_LEN)
        buf.len - varint.MAX_VARINT_LEN + 1
    else
        0;
    var p = pos.*;
    var rem = remaining;
    while (rem > 0 and p < fast_end) : (rem -= 1) {
        const d = try varint.readVarintFast(buf.ptr + p);
        p += d.len;
        if (is_signed) {
            if (comptime @hasDecl(V, "signed")) visitor.signed(id, varint.zigzagDecode(d.value));
        } else {
            if (comptime @hasDecl(V, "unsigned")) visitor.unsigned(id, d.value);
        }
    }
    pos.* = p;
    return rem;
}

/// Decode 4 or 8 little-endian float bytes at `buf[pos..]` and push them to the
/// visitor. Caller guarantees the bytes are present; the loads go through the
/// raw pointer, so no bounds checks in any build mode.
inline fn emitFixlenValue(buf: []const u8, pos: usize, fp64: bool, id: Id, visitor: anytype) void {
    const V = std.meta.Child(@TypeOf(visitor));
    if (fp64) {
        const bits = std.mem.readInt(u64, (buf.ptr + pos)[0..8], .little);
        if (comptime @hasDecl(V, "fp64")) visitor.fp64(id, @bitCast(bits));
    } else {
        const bits = std.mem.readInt(u32, (buf.ptr + pos)[0..4], .little);
        if (comptime @hasDecl(V, "fp32")) visitor.fp32(id, @bitCast(bits));
    }
}

/// Push `n` float-array elements to the visitor: as one run if it declares
/// `fp32Run` / `fp64Run`, one by one otherwise. Caller guarantees the bytes are
/// present at `wire`, at any alignment.
inline fn emitFloatRun(comptime T: type, wire: [*]const u8, n: usize, id: Id, visitor: anytype) void {
    const V = std.meta.Child(@TypeOf(visitor));
    const one = if (T == f64) "fp64" else "fp32";
    const run: []const [@sizeOf(T)]u8 = @as([*]const [@sizeOf(T)]u8, @ptrCast(wire))[0..n];
    if (comptime @hasDecl(V, one ++ "Run")) {
        @field(V, one ++ "Run")(visitor, id, run);
    } else if (comptime @hasDecl(V, one)) {
        for (run) |*e| @field(V, one)(visitor, id, @bitCast(std.mem.readInt(wire_floats.Bits(T), e, .little)));
    }
}

/// Announce an array at its **count word**, before the first element, calling
/// the visitor's `arrayBegin` in whichever of its two forms the visitor declared.
///
/// `void` is the plain announcement. `Error!void` makes the callback a place a
/// verdict can be *raised*, which is what CORELIB_PLAN §6.2.1 needs of the count
/// header: a receiver cap on an array count "is decided at the count header",
/// and §6.3 calls the refusal terminal. A cap compared inside an infallible
/// callback can only set a flag the decoder never sees — the decode then runs
/// on, the elements behind the refused count are still delivered, and a further
/// `feed` consumes instead of repeating the verdict. That is the shape a
/// declared-then-truncated count exposes: `03 64` announces 100 elements and the
/// message ends, so nothing but the header itself can carry the answer.
///
/// The choice is made at comptime from the declared return type, so a visitor
/// that keeps the infallible form pays nothing and needs no change — the two
/// call sites below `try` a call that cannot fail. This mirrors `fixlenBegin`
/// one field kind over, whose fallible form is the same mechanism for a
/// length word.
inline fn announceArray(visitor: anytype, id: Id, kind: ArrayKind, count: usize) Error!void {
    const V = std.meta.Child(@TypeOf(visitor));
    const ret = @typeInfo(@TypeOf(@field(V, "arrayBegin"))).@"fn".return_type.?;
    if (comptime @typeInfo(ret) == .error_union) {
        try visitor.arrayBegin(id, kind, count);
    } else {
        visitor.arrayBegin(id, kind, count);
    }
}

/// Decode a contiguous message in one shot — the fast zero-copy path.
///
/// Every field is pushed to `visitor`; a string/blob payload is passed through
/// the callback as a single slice, with no copy. That slice is valid **only
/// until the callback returns** — the same contract `feed` gives, because the
/// one-shot path has no view exemption (CORELIB_PLAN §6.7.1); a visitor that
/// keeps the value copies it. Surfaces the three-valued outcome of
/// MESSAGE_SPEC §7 — and the refusal §6.3 adds beside them — identically to
/// the streaming path, and on the same two channels: what this call returns and
/// what it raises is the whole answer (§5.2.4), with nothing left to ask
/// afterwards.
///
/// * returns `.complete` (COMPLETE) — `buf` is a valid whole message ending at
///   a field boundary;
/// * returns `.incomplete` (INCOMPLETE) — `buf` ends inside a field or with a
///   sequence still open; more bytes could complete it. This is **not** a
///   rejection — the caller owns end-of-input and decides whether a truncated
///   trailing item is an error for its framing;
/// * `error.InvalidMessage` (INVALID) — `buf` is malformed regardless of what
///   might follow (bad tag, >64-bit varint, oversized length/count, dangling
///   sequence end, nesting past `MAX_DEPTH`, …);
/// * whatever code a visitor callback raised — §6.3's `LimitExceeded` for a
///   receiver cap — which ends the decode there. §6.3 leaves that refusal's
///   surfacing open ("either a **fourth decode outcome**, or a **terminal
///   failure** carrying the `LimitExceeded` code on the error channel"); this
///   library takes the error channel, so the code the caller catches is the
///   whole verdict.
pub fn decode(buf: []const u8, visitor: anytype) Error!Status {
    var is = IStream.init();
    return is.feed(buf, visitor);
}

// --- unit tests -----------------------------------------------------------------

const testing = std.testing;
const OStream = @import("ostream.zig").OStream;

const Probe = struct {
    unsigned_sum: u64 = 0,
    signed_sum: i64 = 0,
    fp32_bits: u32 = 0,
    fp64_bits: u64 = 0,
    str: [64]u8 = undefined,
    str_len: usize = 0,
    begins: u32 = 0,
    ends: u32 = 0,
    array_count: usize = 0,

    pub fn unsigned(self: *Probe, id: Id, v: Unsigned) void {
        self.unsigned_sum +%= v +% id;
    }
    pub fn signed(self: *Probe, id: Id, v: Signed) void {
        self.signed_sum +%= v +% id;
    }
    pub fn fp32(self: *Probe, _: Id, v: f32) void {
        self.fp32_bits = @bitCast(v);
    }
    pub fn fp64(self: *Probe, _: Id, v: f64) void {
        self.fp64_bits = @bitCast(v);
    }
    pub fn string(self: *Probe, _: Id, _: usize, offset: usize, chunk: []const u8) void {
        @memcpy(self.str[offset..][0..chunk.len], chunk);
        self.str_len = offset + chunk.len;
    }
    pub fn arrayBegin(self: *Probe, _: Id, _: ArrayKind, count: usize) void {
        self.array_count = count;
    }
    pub fn sequenceBegin(self: *Probe, _: Id) void {
        self.begins += 1;
    }
    pub fn sequenceEnd(self: *Probe) void {
        self.ends += 1;
    }
};

fn encodeSample(buf: []u8) usize {
    var os = OStream.init(buf);
    os.writeUnsigned(1, 42) catch unreachable;
    os.writeSigned(2, -7) catch unreachable;
    os.writeFp32(3, 1.5) catch unreachable;
    os.writeFp64(4, -2.5) catch unreachable;
    os.writeString(5, "hello") catch unreachable;
    os.writeArrayUnsigned(6, &[_]u16{ 10, 20, 30 }) catch unreachable;
    os.writeSequenceBeginLazy(7) catch unreachable;
    os.writeUnsigned(1, 99) catch unreachable;
    os.writeSequenceEnd() catch unreachable;
    return os.bytesUsed();
}

test "one-shot decode delivers every field" {
    var buf: [128]u8 = undefined;
    const used = encodeSample(&buf);

    var p: Probe = .{};
    try testing.expectEqual(Status.complete, try decode(buf[0..used], &p));
    try testing.expectEqual(@as(u64, 42 + 1 + (10 + 20 + 30) + 6 * 3 + 99 + 1), p.unsigned_sum);
    try testing.expectEqual(@as(i64, -7 + 2), p.signed_sum);
    try testing.expectEqual(@as(u32, @bitCast(@as(f32, 1.5))), p.fp32_bits);
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, -2.5))), p.fp64_bits);
    try testing.expectEqualStrings("hello", p.str[0..p.str_len]);
    try testing.expectEqual(@as(usize, 3), p.array_count);
    try testing.expectEqual(@as(u32, 1), p.begins);
    try testing.expectEqual(@as(u32, 1), p.ends);
}

test "one-byte-at-a-time feed matches one-shot decode" {
    var buf: [128]u8 = undefined;
    const used = encodeSample(&buf);

    var whole: Probe = .{};
    try testing.expectEqual(Status.complete, try decode(buf[0..used], &whole));

    var chunked: Probe = .{};
    var is = IStream.init();
    var st = Status.incomplete;
    for (buf[0..used]) |b| st = try is.feed(&.{b}, &chunked);
    try testing.expectEqual(Status.complete, st);

    try testing.expectEqual(whole.unsigned_sum, chunked.unsigned_sum);
    try testing.expectEqual(whole.signed_sum, chunked.signed_sum);
    try testing.expectEqual(whole.fp32_bits, chunked.fp32_bits);
    try testing.expectEqual(whole.fp64_bits, chunked.fp64_bits);
    try testing.expectEqualStrings("hello", chunked.str[0..chunked.str_len]);
}

test "visitor with no callbacks skips everything (auto-skip)" {
    var buf: [128]u8 = undefined;
    const used = encodeSample(&buf);
    const Nothing = struct {};
    var sink: Nothing = .{};
    _ = try decode(buf[0..used], &sink);
}

test "a partially-declared visitor still has every array element walked" {
    // Auto-skip is per *callback*, not only per message: "a missing method is a
    // no-op, so unhandled fields are skipped automatically" (module docs, §5.2).
    // The elements of an array whose callback the visitor does not declare must
    // still be consumed — they are varints, so the decoder cannot jump them —
    // and the field after the array must arrive intact. The array here is both
    // longer than `BULK_MIN_ELEMS` (so the bulk run is entered without a
    // delivery callback to call) and fed one byte at a time (so the tail loop
    // resumes across chunks in the same shape).
    const UnsignedOnly = struct {
        seen: u64 = 0,
        hits: u32 = 0,
        pub fn unsigned(self: *@This(), id: Id, v: Unsigned) void {
            self.seen +%= v +% id;
            self.hits += 1;
        }
    };

    var buf: [256]u8 = undefined;
    var os = OStream.init(&buf);
    const elems = [_]i64{ -1, 2, -3, 4, -5, 6, -7, 8, -9, 10, -11, 12 };
    os.writeArraySigned(1, &elems) catch unreachable;
    os.writeUnsigned(2, 12345) catch unreachable; // the resync check
    const message = buf[0..os.bytesUsed()];

    var one_shot: UnsignedOnly = .{};
    try testing.expectEqual(Status.complete, try decode(message, &one_shot));
    try testing.expectEqual(@as(u32, 1), one_shot.hits); // the array delivered nothing
    try testing.expectEqual(@as(u64, 12345 + 2), one_shot.seen);

    var chunked: UnsignedOnly = .{};
    var is = IStream.init();
    var st = Status.incomplete;
    for (message) |b| st = try is.feed(&.{b}, &chunked);
    try testing.expectEqual(Status.complete, st);
    try testing.expectEqual(one_shot.hits, chunked.hits);
    try testing.expectEqual(one_shot.seen, chunked.seen);

    // The mirror image — a signed-only visitor and an unsigned array — walks the
    // other element kind the same way.
    const SignedOnly = struct {
        seen: i64 = 0,
        hits: u32 = 0,
        pub fn signed(self: *@This(), id: Id, v: Signed) void {
            self.seen +%= v +% @as(Signed, @intCast(id));
            self.hits += 1;
        }
    };
    var os2 = OStream.init(&buf);
    os2.writeArrayUnsigned(1, &[_]u64{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }) catch unreachable;
    os2.writeSigned(2, -12345) catch unreachable;
    const message2 = buf[0..os2.bytesUsed()];

    var one_shot2: SignedOnly = .{};
    try testing.expectEqual(Status.complete, try decode(message2, &one_shot2));
    try testing.expectEqual(@as(u32, 1), one_shot2.hits);
    try testing.expectEqual(@as(i64, -12345 + 2), one_shot2.seen);

    var chunked2: SignedOnly = .{};
    var is2 = IStream.init();
    var st2 = Status.incomplete;
    for (message2) |b| st2 = try is2.feed(&.{b}, &chunked2);
    try testing.expectEqual(Status.complete, st2);
    try testing.expectEqual(one_shot2.hits, chunked2.hits);
    try testing.expectEqual(one_shot2.seen, chunked2.seen);
}

test "a visitor that cannot descend skips the whole sub-sequence" {
    // §3/§5.2/§6: a sequence opens a fresh id namespace, so a child id means
    // nothing in the enclosing scope. A visitor that declares no `sequenceBegin`
    // is never told the scope was entered, so its children must be consumed and
    // discarded — not delivered, where the nested `id 0` would overwrite the
    // top-level `id 0`.
    const FlatOnly = struct {
        hits: [8]u64 = @splat(0),
        ends: u32 = 0,
        pub fn unsigned(self: *@This(), id: Id, v: Unsigned) void {
            if (id < 8) self.hits[id] = v;
        }
        // Declared without `sequenceBegin`: the scope is still skipped whole, so
        // its end is not reported either.
        pub fn sequenceEnd(self: *@This()) void {
            self.ends += 1;
        }
    };

    // 00 01 | 0E | 00 63 | 07 — unsigned id 0 = 1, then a sequence carrying its
    // own unsigned id 0 = 99.
    var flat: FlatOnly = .{};
    try testing.expectEqual(Status.complete, try decode(&.{ 0x00, 0x01, 0x0E, 0x00, 0x63, 0x07 }, &flat));
    try testing.expectEqual(@as(u64, 1), flat.hits[0]);
    try testing.expectEqual(@as(u32, 0), flat.ends);

    // The full sample decoded by a visitor that *does* declare `sequenceBegin`
    // is unaffected — every nested field still arrives (see the first test).
    var buf: [128]u8 = undefined;
    const used = encodeSample(&buf);
    var flat_sample: FlatOnly = .{};
    try testing.expectEqual(Status.complete, try decode(buf[0..used], &flat_sample));
    // The sample's only nested field is `unsigned id 1 = 99`; the top-level
    // `unsigned id 1 = 42` must be what survives.
    try testing.expectEqual(@as(u64, 42), flat_sample.hits[1]);
}

test "truncated message reports Incomplete, not rejection" {
    // The sample ends with a sequence-end byte; dropping it leaves a sequence
    // open at end-of-input. Per MESSAGE_SPEC §7 that is INCOMPLETE (more bytes
    // could close it), distinct from both COMPLETE and INVALID — never promoted
    // to error.InvalidMessage.
    var buf: [128]u8 = undefined;
    const used = encodeSample(&buf);
    const Nothing = struct {};
    var sink: Nothing = .{};
    try testing.expectEqual(Status.incomplete, try decode(buf[0 .. used - 1], &sink));
}

test "lone dangling 0x80 is Incomplete; a >64-bit varint is InvalidMessage" {
    const Nothing = struct {};
    // A single 0x80 (continuation bit set, no terminating byte) ends inside a
    // varint: INCOMPLETE, not INVALID.
    var sink: Nothing = .{};
    try testing.expectEqual(Status.incomplete, try decode(&.{0x80}, &sink));

    // Eleven continuation bytes overflow any u64 varint: malformed regardless
    // of what follows, so INVALID.
    var sink2: Nothing = .{};
    const all_continuation: [11]u8 = @splat(0x80);
    try testing.expectError(Error.InvalidMessage, decode(&all_continuation, &sink2));
}

test "dangling sequence end is rejected" {
    const Nothing = struct {};
    var sink: Nothing = .{};
    try testing.expectError(Error.InvalidMessage, decode(&.{0x07}, &sink));
}

test "nesting past MAX_DEPTH is rejected" {
    var buf: [512]u8 = undefined;
    // 256 nested sequence starts at id 1: header (1 << 3) | 6 = 0x0E each.
    for (0..256) |i| buf[i] = 0x0E;
    const Nothing = struct {};
    var sink: Nothing = .{};
    var is = IStream.init();
    try testing.expectError(Error.InvalidMessage, is.feed(buf[0..256], &sink));
}

test "field id above ID_MAX is rejected" {
    // header = (2^31 << 3) | 0 — a valid varint whose id exceeds ID_MAX.
    const bytes = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x01, 0x00 };
    const Nothing = struct {};
    var sink: Nothing = .{};
    try testing.expectError(Error.InvalidMessage, decode(&bytes, &sink));
}

test "ID_MAX binds a sequence-end id like any other header (F-0054)" {
    // §4.9/§6.2: `ID_MAX` binds the id of *every* header, including the
    // sequence-end marker whose id is discarded. This is Option B — the id's
    // value is bounded, then discarded — not Option A, which exempted wire 7.
    //
    // Over-ceiling reproducer from the finding, which must be INVALID:
    //   76             — field id 14, wire 6 (SequenceStart): opens a sequence
    //   87 80 80 80 40 — wire 7 (SequenceEnd), id 2^31 (one past ID_MAX)
    var bad_end: Probe = .{};
    try testing.expectError(
        Error.InvalidMessage,
        decode(&.{ 0x76, 0x87, 0x80, 0x80, 0x80, 0x40 }, &bad_end),
    );

    // The same over-ID_MAX id on a value-bearing (unsigned, wire 0) header is
    // INVALID too — one unconditional rule, no per-wire-type branch. Header =
    // (2^31 << 3) | 0 = 2^34, then a 0x00 value byte.
    var bad_unsigned: Probe = .{};
    try testing.expectError(
        Error.InvalidMessage,
        decode(&.{ 0x80, 0x80, 0x80, 0x80, 0x40, 0x00 }, &bad_unsigned),
    );

    // Boundary, separating Option B from both A and C. Header = (id << 3) | 7.
    // id ID_MAX (2^31 - 1) accepts: ((2^31 - 1) << 3) | 7 = 2^34 - 1, encoded
    // 0xFF 0xFF 0xFF 0xFF 0x3F.
    var at_max: Probe = .{};
    try testing.expectEqual(
        Status.complete,
        try decode(&.{ 0x0E, 0xFF, 0xFF, 0xFF, 0xFF, 0x3F }, &at_max),
    );
    try testing.expectEqual(@as(u32, 1), at_max.ends);

    // A non-minimal spelling of an in-range id is still accepted and normalized
    // (§4.1 untouched) — this is what rules out Option C. id 0 spelled in two
    // bytes: 0x87 0x00 decodes to header 7 (wire 7, id 0). Opened by 0x0E.
    var noncanon: Probe = .{};
    try testing.expectEqual(Status.complete, try decode(&.{ 0x0E, 0x87, 0x00 }, &noncanon));
    try testing.expectEqual(@as(u32, 1), noncanon.begins);
    try testing.expectEqual(@as(u32, 1), noncanon.ends);
}

test "reserved fixlen subtypes and bad float lengths are rejected" {
    const Nothing = struct {};
    var sink: Nothing = .{};
    // fixlen subtype 0x4 (reserved): header 0x02, word (1 << 3) | 4.
    try testing.expectError(Error.InvalidMessage, decode(&.{ 0x02, 0x0C, 0x00 }, &sink));
    // fp32 with length 5: word (5 << 3) | 0.
    try testing.expectError(Error.InvalidMessage, decode(&.{ 0x02, 0x28, 0, 0, 0, 0, 0 }, &sink));
    // string/blob subtype in a fixlen array: count 1, word (1 << 3) | 2.
    try testing.expectError(Error.InvalidMessage, decode(&.{ 0x05, 0x01, 0x0A, 0x61 }, &sink));
}

// Records every fixlenBegin call and, if `maxlen` is set, rejects a field whose
// declared length exceeds it — the schema-`maxlen` enforcement point.
const FixlenAnnounce = struct {
    calls: u32 = 0,
    last_id: Id = 0,
    last_subtype: FixlenType = .fp32,
    last_total: usize = 0,
    maxlen: usize = std.math.maxInt(usize),

    pub fn fixlenBegin(self: *FixlenAnnounce, id: Id, subtype: FixlenType, total: usize) Error!void {
        self.calls += 1;
        self.last_id = id;
        self.last_subtype = subtype;
        self.last_total = total;
        if (total > self.maxlen) return Error.InvalidMessage;
    }
};

test "fixlenBegin fires at the length word (id/subtype/total, total 0 included)" {
    // A zero-length string: header (3 << 3) | 2 = 0x1a, word (0 << 3) | 2 = 0x02.
    var s0: FixlenAnnounce = .{};
    try testing.expectEqual(Status.complete, try decode(&.{ 0x1a, 0x02 }, &s0));
    try testing.expectEqual(@as(u32, 1), s0.calls);
    try testing.expectEqual(@as(Id, 3), s0.last_id);
    try testing.expectEqual(FixlenType.string, s0.last_subtype);
    try testing.expectEqual(@as(usize, 0), s0.last_total);

    // A blob carrying its length: header 0x1a, word (5 << 3) | 3 = 0x2b, then 5
    // payload bytes. The subtype reported is what *arrived* (blob).
    var b5: FixlenAnnounce = .{};
    try testing.expectEqual(
        Status.complete,
        try decode(&.{ 0x1a, 0x2b, 1, 2, 3, 4, 5 }, &b5),
    );
    try testing.expectEqual(@as(u32, 1), b5.calls);
    try testing.expectEqual(FixlenType.blob, b5.last_subtype);
    try testing.expectEqual(@as(usize, 5), b5.last_total);
}

test "fixlenBegin latches maxlen INVALID at the length word, no payload byte needed" {
    // The finding's shape: a single over-maxlen string field truncated to end
    // exactly at its length word. header (3 << 3) | 2 = 0x1a, word (10 << 3) | 2
    // = 0x52 — length 10, no payload. With a maxlen of 4 the field is INVALID,
    // and that verdict must not depend on any payload byte arriving.
    const over = [_]u8{ 0x1a, 0x52 };

    // Whole, in one shot.
    var whole: FixlenAnnounce = .{ .maxlen = 4 };
    try testing.expectError(Error.InvalidMessage, decode(&over, &whole));
    try testing.expectEqual(@as(u32, 1), whole.calls);

    // One byte at a time — the length word only completes on the second feed,
    // and INVALID must be raised there, never degrading to INCOMPLETE.
    var chunked: FixlenAnnounce = .{ .maxlen = 4 };
    var is = IStream.init();
    try testing.expectEqual(Status.incomplete, try is.feed(over[0..1], &chunked));
    try testing.expectError(Error.InvalidMessage, is.feed(over[1..2], &chunked));

    // Control: the same truncation with a length inside the bound stays
    // INCOMPLETE — this is an ordering fix, not a blanket reject. The callback
    // still fires (the field was announced); it just does not raise.
    var in_bound: FixlenAnnounce = .{ .maxlen = 64 };
    try testing.expectEqual(Status.incomplete, try decode(&over, &in_bound));
    try testing.expectEqual(@as(u32, 1), in_bound.calls);
    try testing.expectEqual(@as(usize, 10), in_bound.last_total);
}

test "fixlenBegin fires exactly once per fp32/fp64 field, at every chunk split" {
    // §7.2 item 4: the event stream must not depend on how the input is cut up.
    // An fp32/fp64 payload is the one fixlen shape whose header is re-parsed
    // when the payload straddles a chunk boundary (it is carried, not committed
    // to a resume state), so the announcement must be withheld until the whole
    // payload is in hand — otherwise it is delivered once per feed that sees
    // the header.
    //
    // id 0, wire 2 (fixlen); word (4 << 3) | 0 = fp32 len 4; payload 1.0f.
    const fp32_msg = [_]u8{ 0x02, 0x20, 0x00, 0x00, 0x80, 0x3F };
    // id 1, wire 2; word (8 << 3) | 1 = fp64 len 8; payload 1.0.
    const fp64_msg = [_]u8{ 0x0A, 0x41, 0, 0, 0, 0, 0, 0, 0xF0, 0x3F };

    inline for (.{ fp32_msg, fp64_msg }) |msg| {
        var whole: FixlenAnnounce = .{};
        try testing.expectEqual(Status.complete, try decode(&msg, &whole));
        try testing.expectEqual(@as(u32, 1), whole.calls);

        // Every possible split point, including the payload-straddling ones.
        for (0..msg.len + 1) |cut| {
            var split: FixlenAnnounce = .{};
            var is = IStream.init();
            _ = try is.feed(msg[0..cut], &split);
            try testing.expectEqual(Status.complete, try is.feed(msg[cut..], &split));
            try testing.expectEqual(whole.calls, split.calls);
            try testing.expectEqual(whole.last_subtype, split.last_subtype);
            try testing.expectEqual(whole.last_total, split.last_total);
        }

        // One byte at a time — the worst case for a carried header.
        var one_by_one: FixlenAnnounce = .{};
        var is1 = IStream.init();
        var st = Status.incomplete;
        for (msg) |b| st = try is1.feed(&[_]u8{b}, &one_by_one);
        try testing.expectEqual(Status.complete, st);
        try testing.expectEqual(whole.calls, one_by_one.calls);
    }
}

test "fixlenBegin count is chunk-independent across a mixed fixlen message" {
    // The same invariant over a message that mixes all four fixlen subtypes, so
    // a float field re-announcing itself cannot hide behind a neighbouring
    // string's committed payload state.
    var buf: [128]u8 = undefined;
    var os = OStream.init(&buf);
    try os.writeFp32(1, 1.5);
    try os.writeString(2, "chunk me");
    try os.writeFp64(3, -2.5);
    try os.writeBlob(4, &.{ 1, 2, 3 });
    try os.writeFp32(5, 0.0);
    const msg = buf[0..os.bytesUsed()];

    var whole: FixlenAnnounce = .{};
    try testing.expectEqual(Status.complete, try decode(msg, &whole));
    try testing.expectEqual(@as(u32, 5), whole.calls);

    for (1..4) |step| {
        var chunked: FixlenAnnounce = .{};
        var is = IStream.init();
        var st = Status.incomplete;
        var off: usize = 0;
        while (off < msg.len) : (off += step) {
            const end = @min(off + step, msg.len);
            st = try is.feed(msg[off..end], &chunked);
        }
        try testing.expectEqual(Status.complete, st);
        try testing.expectEqual(whole.calls, chunked.calls);
    }
}

test "an INVALID verdict latches: later feeds repeat it" {
    // §5.2 marks INVALID terminal ("can more bytes change it? — no"): after a
    // rejection the decoder must not resynchronize on the bytes that follow the
    // malformed construct, and no later `feed` may answer `.complete` for a
    // stream it has already declared malformed.
    var p: Probe = .{};
    var is = IStream.init();
    try testing.expectError(Error.InvalidMessage, is.feed(&.{0x07}, &p)); // dangling end

    // A well-formed field after the rejection: neither decoded nor accepted.
    try testing.expectError(Error.InvalidMessage, is.feed(&.{ 0x00, 0x2A }, &p));
    try testing.expectEqual(@as(u64, 0), p.unsigned_sum);

    // An empty chunk — asking the decoder where it stands without handing it
    // any bytes, which is the whole job the removed `status` accessor did —
    // repeats the verdict instead of answering `.complete`.
    try testing.expectError(Error.InvalidMessage, is.feed(&.{}, &p));

    // `reset` is the documented way out.
    is.reset();
    try testing.expectEqual(Status.complete, try is.feed(&.{ 0x00, 0x2A }, &p));
    try testing.expectEqual(@as(u64, 42), p.unsigned_sum);
}

test "a receiver-side LimitExceeded is terminal, and is not INVALID" {
    // §6.3: a receiver limit says nothing about the bytes' validity, so it is
    // never `InvalidMessage` and never the `.invalid` outcome — but the same
    // clause calls it "a **terminal**, receiver-local **policy** rejection" that
    // "terminates a decode on *well-formed* input". Terminal means latched: the
    // parse was abandoned mid-message, so continuing would resynchronize on the
    // refused field's own payload.
    const Limiter = struct {
        pub fn fixlenBegin(_: *@This(), _: Id, _: FixlenType, total: usize) Error!void {
            if (total > 4) return Error.LimitExceeded; // the receiver's cap
        }
        pub fn unsigned(_: *@This(), _: Id, _: Unsigned) void {
            unreachable; // nothing may be decoded after the refusal
        }
    };
    var lim: Limiter = .{};
    var is = IStream.init();
    // header (3 << 3) | 2 = 0x1a, word (10 << 3) | 2 = 0x52 — a 10-byte string.
    try testing.expectError(Error.LimitExceeded, is.feed(&.{ 0x1a, 0x52 }, &lim));
    // The verdict is re-reported, code and all, to an empty chunk: the refusal
    // is terminal, and it is `LimitExceeded` — never `InvalidMessage`.
    try testing.expectError(Error.LimitExceeded, is.feed(&.{}, &lim));

    // The refused payload's bytes are not re-read as fields: `0x00 0x2A` would
    // decode as unsigned id 0 = 42 on a decoder that resynchronized.
    try testing.expectError(Error.LimitExceeded, is.feed(&.{ 0x00, 0x2A }, &lim));

    // `reset` clears this verdict exactly as it clears the INVALID one: an
    // in-bound string (word (0 << 3) | 2 = 0x02) then decodes normally.
    is.reset();
    try testing.expectEqual(Status.complete, try is.feed(&.{ 0x1a, 0x02 }, &lim));
}

test "the latch keeps the §6.3 codes apart: the code that was raised is the code re-reported" {
    // §6.3 keeps five distinct codes and requires a policy rejection to stay
    // distinguishable from a malformed message. The error channel is where that
    // distinction lives — `feed` re-reports exactly the code that was raised,
    // §6.3's `LimitExceeded` or §6.6.3's `InvalidArgument`, and never
    // `InvalidMessage`.
    const Raiser = struct {
        code: Error,
        pub fn fixlenBegin(self: *@This(), _: Id, _: FixlenType, _: usize) Error!void {
            return self.code;
        }
    };
    for ([_]Error{ Error.LimitExceeded, Error.InvalidArgument }) |code| {
        var v: Raiser = .{ .code = code };
        var is = IStream.init();
        // header (3 << 3) | 2 = 0x1a, word (10 << 3) | 2 = 0x52 — a 10-byte string.
        try testing.expectError(code, is.feed(&.{ 0x1a, 0x52 }, &v));
        // The code survives the latch: the further feed repeats that one code,
        // not its neighbour and not `InvalidMessage` — for a chunk of bytes and
        // for an empty one alike.
        try testing.expectError(code, is.feed(&.{ 0x00, 0x2A }, &v));
        try testing.expectError(code, is.feed(&.{}, &v));
    }
}

test "decoder reuse via reset" {
    var buf: [128]u8 = undefined;
    const used = encodeSample(&buf);
    const Nothing = struct {};
    var sink: Nothing = .{};
    var is = IStream.init();
    try testing.expectError(Error.InvalidMessage, is.feed(&.{0x07}, &sink));
    is.reset();
    try testing.expectEqual(Status.complete, try is.feed(buf[0..used], &sink));
}

test "a fallible arrayBegin refuses at the count word, and the refusal is terminal" {
    // CORELIB_PLAN §6.2.1 puts a receiver cap on an array count at the **count
    // header**; §6.3 makes the refusal terminal. `03 64` is the shape that only
    // the header can answer: an unsigned array at id 0 declaring 100 elements,
    // and the message ends before the first of them. A cap compared inside an
    // infallible `arrayBegin` would set a flag the decoder never sees, so the
    // decode would answer INCOMPLETE and a further feed would consume the
    // elements that follow.
    const Capper = struct {
        counts: usize = 0,
        pub fn arrayBegin(self: *@This(), _: Id, _: ArrayKind, count: usize) Error!void {
            self.counts += 1;
            if (count > 16) return Error.LimitExceeded;
        }
        pub fn unsigned(_: *@This(), _: Id, _: Unsigned) void {
            unreachable; // nothing may be decoded after the refusal
        }
    };
    var v: Capper = .{};
    var is = IStream.init();
    try testing.expectError(Error.LimitExceeded, is.feed(&.{ 0x03, 0x64 }, &v));
    // Terminal: re-reported to an empty probe, and the elements that arrive
    // after it are not consumed as a continuation of the refused array.
    try testing.expectError(Error.LimitExceeded, is.feed(&.{}, &v));
    try testing.expectError(Error.LimitExceeded, is.feed(&.{ 0x01, 0x02 }, &v));
    try testing.expectEqual(@as(usize, 1), v.counts);

    // A count the cap admits is announced and decoded as before: the fallible
    // form does not turn every array into a rejection. `03 08` declares 8
    // elements; two of them arrive, so the message is INCOMPLETE.
    is.reset();
    const OkVisitor = struct {
        seen: usize = 0,
        pub fn arrayBegin(self: *@This(), _: Id, _: ArrayKind, count: usize) Error!void {
            self.seen = count;
        }
        pub fn unsigned(_: *@This(), _: Id, _: Unsigned) void {}
    };
    var okv: OkVisitor = .{};
    try testing.expectEqual(Status.incomplete, try is.feed(&.{ 0x03, 0x08, 0x01, 0x02 }, &okv));
    try testing.expectEqual(@as(usize, 8), okv.seen);
}

test "an infallible arrayBegin is still accepted, and the fixlen-array arm dispatches too" {
    // The two forms are chosen at comptime from the declared return type, so a
    // visitor written before the fallible form existed needs no change — and
    // both array arms (varint and fixlen) go through the same dispatch.
    var p: Probe = .{};
    var is = IStream.init();
    // `03 08` + two elements: infallible, announced, no error.
    try testing.expectEqual(Status.incomplete, try is.feed(&.{ 0x03, 0x08, 0x01, 0x02 }, &p));
    try testing.expectEqual(@as(usize, 8), p.array_count);

    // A fixlen (fp32) array: header (0 << 3) | 5 = 0x05, count 2, fixlen_word
    // (4 << 3) | 0 = 0x20, and the message ends before the elements.
    const FallibleFix = struct {
        kind: ?ArrayKind = null,
        count: usize = 0,
        pub fn arrayBegin(self: *@This(), _: Id, kind: ArrayKind, count: usize) Error!void {
            self.kind = kind;
            self.count = count;
            if (count > 1) return Error.LimitExceeded;
        }
    };
    var f: FallibleFix = .{};
    var is2 = IStream.init();
    try testing.expectError(Error.LimitExceeded, is2.feed(&.{ 0x05, 0x02, 0x20 }, &f));
    try testing.expectEqual(ArrayKind.fp32, f.kind.?);
    try testing.expectEqual(@as(usize, 2), f.count);
    try testing.expectError(Error.LimitExceeded, is2.feed(&.{}, &f));
}
