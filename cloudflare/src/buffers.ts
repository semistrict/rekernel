// SPDX-License-Identifier: MIT

/**
 * Gives back the memory of bytes that nobody uses any more. V8 would do so once buffers have grown by about 64 MiB,
 * but an isolate has 128 MiB, and the guest's memory takes much of them.
 */
export function release(bytes: Uint8Array | null): void {
	// Not if it is a part of something else.
	if (bytes?.buffer instanceof ArrayBuffer && bytes.byteLength === bytes.buffer.byteLength) bytes.buffer.transfer(0);
}
