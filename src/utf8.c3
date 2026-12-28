module cub;
import std;

// UTF-8 helpers. Byte offsets stay canonical everywhere. A valid sequence of 1-4
// bytes is one unit; a malformed lead, a stray continuation byte or a truncated or
// otherwise invalid sequence is one unit per byte (REPLACEMENT_CHAR).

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

// Largest prefix length <= min(len, max_len) that does not split a UTF-8 sequence.
// Assumes at least min(len, max_len) valid bytes are readable at `s`.
fn int utf8_truncate_len(char* s, int len, int max_len)
{
  if (len <= 0 || max_len <= 0) return 0;
  if (len <= max_len) return len;
  int n = max_len;
  int lead = n;
  while (lead > 0 && is_utf8_cont(s[lead - 1])) lead--;
  if (lead == 0) return 0;
  lead--;
  sz seq = utf8_seq_len(s[lead]);
  if ((sz)(n - lead) < seq) return lead;
  return n;
}

// Decodes seq, which must be exactly one announced sequence (utf8_seq_len bytes);
// false when it is overlong, out of range or a surrogate.
fn bool utf8_decode_seq(char[] seq, uint* cp)
{
  uint b0 = (uint)seq[0];
  switch (seq.len)
  {
    case 1:
      if (b0 >= 0x80) return false;
      *cp = b0;
      return true;
    case 2:
      if (!is_utf8_cont(seq[1])) return false;
      *cp = ((b0 & 0x1F) << 6) | ((uint)seq[1] & 0x3F);
      return true;
    case 3:
      if (!is_utf8_cont(seq[1]) || !is_utf8_cont(seq[2])) return false;
      uint cp3 = ((b0 & 0x0F) << 12) | (((uint)seq[1] & 0x3F) << 6) | ((uint)seq[2] & 0x3F);
      if (cp3 < 0x800 || (cp3 >= 0xD800 && cp3 <= 0xDFFF)) return false;
      *cp = cp3;
      return true;
    case 4:
      if (!is_utf8_cont(seq[1]) || !is_utf8_cont(seq[2]) || !is_utf8_cont(seq[3])) return false;
      uint cp4 = ((b0 & 0x07) << 18) | (((uint)seq[1] & 0x3F) << 12) | (((uint)seq[2] & 0x3F) << 6) | ((uint)seq[3] & 0x3F);
      if (cp4 < 0x10000 || cp4 > MAX_CODEPOINT) return false;
      *cp = cp4;
      return true;
    default:
      return false;
  }
}

// Decodes the unit starting at s[0] within s.len bytes: a valid sequence consumes its
// announced length, anything malformed consumes one byte as REPLACEMENT_CHAR.
fn uint utf8_unit(char[] s, sz* used)
{
  char b0 = s[0];
  if ((b0 & 0x80) == 0)
  {
    *used = 1;
    return (uint)b0;
  }
  sz n = utf8_seq_len(b0);
  if (n > 1 && s.len >= n)
  {
    uint cp;
    if (utf8_decode_seq(s[:n], &cp))
    {
      *used = n;
      return cp;
    }
  }
  *used = 1;
  return REPLACEMENT_CHAR;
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

// Decodes units across TextBuf leaf chunks; a sequence may straddle two chunks.
// Bytes read ahead while deciding whether a sequence is valid are kept in a small
// pushback so an invalid sequence stays one unit per byte.
struct CharIter
{
  ChunkIter chunks;
  char[] chunk;
  sz idx;
  sz pos;
  char[16] back;
  sz back_i;
  sz back_len;
}

fn CharIter TextBuf.chars_from(&self, sz byte_pos)
{
  return { .chunks = self.iter_from(byte_pos), .pos = byte_pos };
}

fn bool CharIter.read_byte(&self, char* out)
{
  if (self.back_i < self.back_len)
  {
    *out = self.back[self.back_i];
    self.back_i += 1;
    if (self.back_i == self.back_len)
    {
      self.back_i = 0;
      self.back_len = 0;
    }
    return true;
  }
  if (self.idx >= self.chunk.len)
  {
    self.chunk = self.chunks.next();
    self.idx = 0;
    if (self.chunk.len == 0) return false;
  }
  *out = self.chunk[self.idx];
  self.idx += 1;
  return true;
}

// Pushes bytes (in forward order) back in front of the unread stream.
fn void CharIter.unread(&self, char[] bytes)
{
  if (bytes.len == 0) return;
  sz rem = self.back_len - self.back_i;
  char[16] tmp;
  mem::copy(&tmp[0], bytes.ptr, bytes.len);
  if (rem > 0) mem::copy(&tmp[bytes.len], &self.back[self.back_i], rem);
  sz total = bytes.len + rem;
  assert(total <= tmp.len, "CharIter pushback overflow");
  mem::copy(&self.back[0], &tmp[0], total);
  self.back_i = 0;
  self.back_len = total;
}

// Next unit: codepoint, start offset and byte length. False at end of text.
fn bool CharIter.next(&self, uint* cp, sz* start, sz* len)
{
  char b0;
  if (!self.read_byte(&b0)) return false;
  sz at = self.pos;
  *start = at;
  if ((b0 & 0x80) == 0)
  {
    *cp = (uint)b0;
    *len = 1;
    self.pos = at + 1;
    return true;
  }
  sz n = utf8_seq_len(b0);
  if (n == 1)
  {
    *cp = REPLACEMENT_CHAR;
    *len = 1;
    self.pos = at + 1;
    return true;
  }
  char[4] seq;
  seq[0] = b0;
  sz got = 1;
  while (got < n)
  {
    char b;
    if (!self.read_byte(&b)) break;
    seq[got] = b;
    got += 1;
    if (!is_utf8_cont(b)) break;
  }
  sz used;
  uint c = utf8_unit(seq[:got], &used);
  if (got > used) self.unread(seq[used:got - used]);
  *cp = c;
  *len = used;
  self.pos = at + used;
  return true;
}
