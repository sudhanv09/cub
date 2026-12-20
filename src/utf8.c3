module cub;
import std;

// UTF-8 helpers. Byte offsets stay canonical everywhere; a "character" is a lead
// (non-continuation) byte plus the continuation bytes that follow it.

const uint REPLACEMENT_CHAR = 0xFFFD;
const uint MAX_CODEPOINT    = 0x10FFFF;

fn bool is_utf8_cont(char c) @inline => (c & 0xC0) == 0x80;

// Counts lead (non-continuation) bytes 8 at a time: a continuation byte is 10xxxxxx,
// so `x & ~(x << 1)` keeps bit 7 exactly where bit 7 is set and bit 6 is clear.
fn sz count_chars_slice(char[] bytes)
{
  sz count = 0;
  sz i     = 0;
  for (; i + 8 <= bytes.len; i += 8)
  {
    ulong x;
    mem::copy(&x, &bytes[i], 8);
    count += 8 - (sz)(x & ~(x << 1) & 0x8080808080808080).popcount();
  }
  for (; i < bytes.len; i++)
  {
    if (!is_utf8_cont(bytes[i])) count += 1;
  }
  return count;
}

// Sequence length announced by a lead byte; 1 for ASCII and for bytes that cannot start a sequence.
fn sz utf8_seq_len(char lead) @inline
{
  if (lead < 0x80) return 1;
  if (lead >= 0xC2 && lead <= 0xDF) return 2;
  if (lead >= 0xE0 && lead <= 0xEF) return 3;
  if (lead >= 0xF0 && lead <= 0xF4) return 4;
  return 1;
}

// Decodes a complete sequence of utf8_seq_len(seq[0]) bytes; REPLACEMENT_CHAR when malformed.
fn uint utf8_decode_seq(char[] seq)
{
  uint b0 = seq[0];
  switch (seq.len)
  {
    case 1:
      return b0 < 0x80 ? b0 : REPLACEMENT_CHAR;
    case 2:
      return ((b0 & 0x1F) << 6) | ((uint)seq[1] & 0x3F);
    case 3:
      uint cp3 = ((b0 & 0x0F) << 12) | (((uint)seq[1] & 0x3F) << 6) | ((uint)seq[2] & 0x3F);
      if (cp3 < 0x800 || (cp3 >= 0xD800 && cp3 <= 0xDFFF)) return REPLACEMENT_CHAR;
      return cp3;
    case 4:
      uint cp4 = ((b0 & 0x07) << 18) | (((uint)seq[1] & 0x3F) << 12) | (((uint)seq[2] & 0x3F) << 6) | ((uint)seq[3] & 0x3F);
      if (cp4 < 0x10000 || cp4 > MAX_CODEPOINT) return REPLACEMENT_CHAR;
      return cp4;
    default:
      return REPLACEMENT_CHAR;
  }
}

// Decodes the character starting at s[*i] and advances *i past it (always at least one byte).
fn uint utf8_next(char[] s, sz* i)
{
  sz at  = *i;
  sz n   = utf8_seq_len(s[at]);
  sz got = 1;
  while (got < n && at + got < s.len && is_utf8_cont(s[at + got])) got += 1;
  *i = at + got;
  return got == n ? utf8_decode_seq(s[at:n]) : REPLACEMENT_CHAR;
}

// Start of the last character in s (s.len when empty), for deleting one character from a prompt.
fn sz utf8_last_char_start(String s)
{
  if (s.len == 0) return 0;
  sz i = s.len - 1;
  while (i > 0 && is_utf8_cont(s[i]) && s.len - i < 4) i -= 1;
  return i;
}

fn sz encode_utf8(uint cp, char[4]* out)
{
  if (cp < 0x80)
  {
    (*out)[0] = (char)cp;
    return 1;
  }
  if (cp < 0x800)
  {
    (*out)[0] = (char)(0xC0 | (cp >> 6));
    (*out)[1] = (char)(0x80 | (cp & 0x3F));
    return 2;
  }
  if (cp >= 0xD800 && cp <= 0xDFFF) return 0;
  if (cp < 0x10000)
  {
    (*out)[0] = (char)(0xE0 | (cp >> 12));
    (*out)[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    (*out)[2] = (char)(0x80 | (cp & 0x3F));
    return 3;
  }
  if (cp <= MAX_CODEPOINT)
  {
    (*out)[0] = (char)(0xF0 | (cp >> 18));
    (*out)[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    (*out)[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    (*out)[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
  }
  return 0;
}

// Decodes characters across TextBuf leaf chunks; a sequence may straddle two chunks.
struct CharIter
{
  ChunkIter chunks;
  char[] chunk;
  sz idx;
  sz pos;
}

fn CharIter TextBuf.chars_from(&self, sz byte_pos)
{
  return { .chunks = self.iter_from(byte_pos), .pos = byte_pos };
}

// Next character: codepoint, start offset and byte length. False at end of text.
fn bool CharIter.next(&self, uint* cp, sz* start, sz* len)
{
  if (self.idx >= self.chunk.len)
  {
    self.chunk = self.chunks.next();
    self.idx = 0;
    if (self.chunk.len == 0) return false;
  }

  char[4] seq;
  seq[0] = self.chunk[self.idx];
  self.idx += 1;
  sz n   = utf8_seq_len(seq[0]);
  sz got = 1;
  while (got < n)
  {
    if (self.idx >= self.chunk.len)
    {
      self.chunk = self.chunks.next();
      self.idx = 0;
      if (self.chunk.len == 0) break;
    }
    char b = self.chunk[self.idx];
    if (!is_utf8_cont(b)) break;
    seq[got] = b;
    got += 1;
    self.idx += 1;
  }

  *cp = got == n ? utf8_decode_seq(seq[:n]) : REPLACEMENT_CHAR;
  *start = self.pos;
  *len = got;
  self.pos += got;
  return true;
}
