// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// picture.mjs FILE WIDTH HEIGHT: whether the PNG file has what picture.c draws.
import { readFileSync } from "node:fs";
import { inflateSync } from "node:zlib";

const [file, width, height] = [process.argv[2], Number(process.argv[3]), Number(process.argv[4])];
const png = readFileSync(file);
const data = [];
for (let at = 8; at < png.length;) {
  const length = png.readUInt32BE(at), type = png.toString("latin1", at + 4, at + 8), body = png.subarray(at + 8, at + 8 + length);
  if (type === "IHDR" && (body.readUInt32BE(0) !== width || body.readUInt32BE(4) !== height || body[8] !== 8 || body[9] !== 2)) {
    throw new Error(`${body.readUInt32BE(0)}x${body.readUInt32BE(4)}, ${body[8]} bits, colour type ${body[9]}`);
  }
  if (type === "IDAT") data.push(body);
  at += length + 12;
}
const lines = inflateSync(Buffer.concat(data)), stride = 1 + width * 3;
if (lines.length !== stride * height) throw new Error(`${lines.length} bytes`);
for (let y = 0; y < height; y++) {
  for (let x = 0; x < width; x++) {
    const at = y * stride + 1 + x * 3, [red, green, blue] = lines.subarray(at, at + 3);
    if (red !== Math.floor(x * 255 / (width - 1)) || green !== Math.floor(y * 255 / (height - 1)) || blue !== 0) {
      throw new Error(`at ${x}, ${y}: ${red} ${green} ${blue}`);
    }
  }
}
