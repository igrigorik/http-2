## main

### Bugfixes

* Add and enforce a max number of receivable continuation frames (which prevends a CONTINUATION flood attack with 0-length frames).
* Raise an error if the hpack decoded integer is over 32 bits.
* Validate previously created (via PRIORITY frame) streams on first HEADERS.
* Raise error if trailer headers contain pseudo-headers.
* The setting custom max header list size should be set for local settings.
* Do not allow a server to create streams on clients when sending a HEADERS frame.
* Raise a protocol error if a request stream with payload and a content-length header closes before writing the whole payload.

## 1.3.2

### Bugfixes

Fix rbs signatures for frame records which carry a :method (should be typed as "String")

## 1.3.1

### Bugfixes

* Allow DATA frames to be emitted after streams have been locally reset, as the spec mandates (the peer may have already sent them before processing the frame reset).

## 1.3.0

### Improvements

* PRIORITY frame handling will create the stream object, but not yielded it to the user via the `:stream` callback; it'll eventually be yielded by the time the corresponding HEADERS frame comes in.
* internally, settings are stored in struct objects, which improve memory usage and methods lookups when compared to the previous Hash representation, and should reduce the potential for typos.

### Bugfixes

* Fixed handling of the SETTINGS_HEADER_TABLE_SIZE setting, which besides setting the max table size on the wrong encoder, was doing so without sending back the table size update in the subsequent header block.
* The SETTINGS_MAX_HEADER_LIST_SIZE setting is now enforced, gating the header block decoding flow; the setting renegotiation is therefore not ignored anymore.
* PUSH_PROMISE streams are now disallowed for clients, and discarded when SETTINGS_ENABLE_PUSH is set to 0 on servers. It also respects the SETTINGS_MAX_CONCURRENT_STREAMS setting.

### Internal changes

* `HTTP2::Compressor` and `HTTP2::Decompressor`'s `#table_size=` method renamed to `#max_table_size=`. It's an API breaking change, but from components considered internal to the core.

### Chore

* HPACK conformance tests were (re)added to the test suite.

## 1.2.3

### Improvements

Connection and HPACK settings are now kept in a Settings container object, a struct-like class; this improves storage of settings (Struct objects use less memory than Hashes), reduces allocations (previously, some of the hashes had to merge with defaults downstream), and improves lookups (Struct accessors > Hash lookups).

### Bugfixes

* h2c initiated streams will now correctly close the request stream for bodyless(like-GET) requests.
* negative stream ids are now checked against.
* negative or 0 WINDOW_UPDATE increments are now checked against.
* memory leak fixed around streams recently closed bookkeeping.

### Chore

LICENSE file was accidentally left out of previous release bundles.

## 1.2.2

### Bugfixes

* allow completion of streams lower than last stream id after receiving a GOAWAY frame for stream 0 (connection), in conformance with RFC 9113 Section 6.8.
  * in the process, a new connection state, `:closing`, has been introduced, to identify connections which do not accept new streams BUT allow existing streams to be processed to completion, and will also process control-flow frames to aid in the process. A note that the public API `HTTP2::Connection#closed?` will also return true for that new state (besides `:closed`).
* local and remote SETTINGS_MAX_CONCURRENT_STREAMS setting is now enforced correctly, i.e. the client should not allow the creation of new streams based on the remote setting, whereas the local setting will be applied by the server side when activating a stream.

## 1.2.1

* fix: encode the string to binary when using `String#bytesplice` (if the string is UTF-8 and the range would split multibyte characters, bytesplicing raises an error).

## 1.2.0

### Improvements

A lot of optimizations around reducing allocated objects, avoiding expensive frequent operations, and simpler data structures. A few highlights:

* precompute huffman padding bytes.
* use `String#bytesplice` (when available) to save an intermediate string in buffer ops.
* bookkeep header dynamic table offsets to improve lookups.
* streams recently closed: use `Hash#delete_if` with early break instead of `Hash#delete_while` to avoid intermediate hash.
* Store frame flags as integers instead of arrays of symbols in frame hashes.
  * NOTE: while frame hashes are an internal representation, they get exposed via `:frame_received` or `:frame_sent` callbacks. in case you're relying on the `:flags` field, you'll have to adapt your code accordingly.

## 1.1.3

HTTP2::FrameBuffer#clear: clears the buffered data chunks

this API is useful for clients which want to react to a peer GOAWAY frame by cleaning the buffer before closing the stream

## 1.1.2

* allow sending and receiving multiple GOAWAY frames, as per RFC 9113, section 6.8

## 1.1.1

### Bugfixes

* frame buffer was accidentally changing encoding before header packing, which raise invalid compatible encoding errors, due to usage of "String#". this was fixed by using internal `append_str´, which does not touch encoding, and calling `String.force_encoding` in case the buffer is a mutable string passed by the user.
* dup PING frame payload passed by the user; while not really resulting in invalid encoding, the change of the input string could surprise the caller, since this would be expected to be stored somewhere so the peer PING frame can be matched on receive.


### Improvements

Simplified `String#transition`, making sure it only does state machine transitions (the rest is handled outside of it).

## 1.1.0

Several changes which improved performance for the common cases. A few highlights:

* Opting into ruby 3.4 features when possible (such as `String#append_as_bytes` instead of `String#<<`)
* reducing string and array allocations on several places (connection management, frame generation, hpack header compression, etc)
* "streams recently closed" not having to regenerate the list when not necessary

## 1.0.2

### Improvements

* Freezing static tables (used for header huffman coding) correctly. This makes them shareable, which makes `http-2` usable across ractors.
* Moved buffer helpers from String refinements into mixins. Refinements impose a relevant performance penalty, unfortunately, despite its cleaner API.

## 1.0.1

### Improvements

* discard closed streams from the connection (reduces memory consumption).

### Bugfixes

* allow RST_STREAM frames to be ignored on closed streams.
* prevent already closed streams from being initialized again.

## 1.0.0

### Breaking changes

Set ruby 2.7 as the lowest supported ruby version.

There are no public API breaking changes.

### Improvements

* it passes the h2spec compliance suite.
* RBS signatures.
* ruby 3.3: Backporting required `base64` lib support (`base64` will no longer be in standard lib)
* Using the `:buffer` kwarg from `Array#pack` to reduce string allocations
* Using `#drop_while` enumerable function to drop timed out recently closed streams, which reduced the complexity of it from O(n) to O(log n), making a difference in a few benchmarks.
* optimization for header decompression of static headers.
  * it was identified that traversing the static headers table for each incoming header was one of the bottlenecks, and it was O(n) for all cases where there was not an exact match. In order to circumvent this, an additional table derived from the static headers table with the header field as lookup key was created, which eliminated the main bottleneck (at the cost of roughly 1.5Kb extra).
* `HTTPX::Buffer` has been removed, and was replaced by `String` usage with an enhanced API via refinements.
* Using `String#byteslice` in significant chunks of the parsing process.
* Removed usage of `Time.now` and replaced it with monotonic time calculations.
* avoid needless header downcase calls.
* using class_eval instead of define_method for performant lookups.
* support for the ORIGIN frame.

### Bugfixes

* force-encode data payloads to ascii while creating DATA frames.
* fixed "string too short" error when reading headers with no value.
* fixed HTTP/2 trailers (particularly the case where an end-headers flag is sent before the data, and another after data, which also closes the stream, which is valid spec-wise).
* fixed comparison on callbacks when the returned value overwrite `eql?`.
* bugfix: fixed bookkeeping of recently-closed streams.
* bugfix: wrong window update accounting check causing random flow control errors.
* bugfix: allow stream to send empty end-stream DATA frame even if remote window is exhausted.
* fix: the connection window was being updated when receiving WINDOW_UPDATEs for a stream.
* bugfix: do not update connection remote window on SETTINGS frame (aka the Cloudfront issue).
* do not close stream when receiving frames from streams we've refused locally

### Chore

Removing `base64` library usage for ruby 3.3 or higher (as it's going to be removed from bundled gems).
