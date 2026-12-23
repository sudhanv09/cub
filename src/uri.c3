module cub;
import std;

// text/uri-list (RFC 2483) parsing for file drops: one local path per line, CRLF or
// LF terminated, '#' comments and empty lines skipped, file:// URIs percent-decoded
// to UTF-8 paths. Non-file URIs and remote file hosts are ignored. Output is a
// NUL-separated list of paths (the same shape cub_dir_list returns).

fn int hex_value(char c)
{
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

fn bool ascii_case_eq(String s, String lower)
{
  if (s.len != lower.len) return false;
  for (sz i = 0; i < s.len; i++)
  {
    char c = s[i];
    if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    if (c != lower[i]) return false;
  }
  return true;
}

fn bool is_uri_space(char c) @inline => c == ' ' || c == '\t' || c == '\r';

// Appends the decoded path of one URI line, or nothing when the line is not a local
// file URI.
fn void uri_line_append(String line, DString* out)
{
  if (line.len < 7 || line[0] == '#') return;
  for (sz i = 0; i < line.len; i++)
  {
    if (line[i] == 0) return; // NUL cannot name a path
  }
  if (!ascii_case_eq(line[:7], "file://")) return;
  sz pos = 7;
  sz auth_start = pos;
  while (pos < line.len && line[pos] != '/' && line[pos] != '?' && line[pos] != '#') pos++;
  String authority = line[auth_start:pos - auth_start];
  if (authority.len > 0 && !ascii_case_eq(authority, "localhost")) return;
  if (pos >= line.len || line[pos] != '/') return;
  sz path_start = pos;
  sz path_end = pos;
  while (path_end < line.len && line[path_end] != '?' && line[path_end] != '#') path_end++;
  String raw = line[path_start:path_end - path_start];
  if (raw.len == 0) return;

  sz before = out.len();
  sz i = 0;
  while (i < raw.len)
  {
    char c = raw[i];
    if (c == '%' && i + 2 < raw.len)
    {
      int hi = hex_value(raw[i + 1]);
      int lo = hex_value(raw[i + 2]);
      if (hi >= 0 && lo >= 0)
      {
        char decoded = (char)((hi << 4) | lo);
        if (decoded == 0) { out.chop(before); return; }
        out.append(decoded);
        i += 3;
        continue;
      }
    }
    out.append(c);
    i++;
  }
  if (out.len() == before) return;
  out.append_char(0);
}

// True when `data[:len]` has at least one local file:// URI and every non-empty,
// non-comment line is a valid local file:// URI. Used to gate text/plain drops.
fn bool uri_list_all_file_uris(char* data, long len)
{
  if (data == null || len <= 0) return false;
  @pool()
  {
    DString scratch = dstring::temp();
    String all = ((String)data[:len]);
    bool has_uri = false;
    sz start = 0;
    while (start <= all.len)
    {
      sz end = start;
      while (end < all.len && all[end] != '\n') end++;
      String line = all[start:end - start];
      while (line.len > 0 && is_uri_space(line[line.len - 1])) line = line[:line.len - 1];
      sz lead = 0;
      while (lead < line.len && (line[lead] == ' ' || line[lead] == '\t')) lead++;
      if (lead > 0) line = line[lead..];
      if (line.len > 0 && line[0] != '#')
      {
        sz before = scratch.len();
        uri_line_append(line, &scratch);
        if (scratch.len() == before) return false;
        has_uri = true;
      }
      if (end >= all.len) break;
      start = end + 1;
    }
    return has_uri;
  };
}

// Parses a URI list into `out`; returns the total NUL-separated length and copies it
// only when it fits in cap bytes. Invalid arguments return 0.
fn long uri_list_parse(char* data, long len, char* out, long cap)
{
  if (len < 0 || (data == null && len > 0)) return CUB_E_INVALID;
  if (len == 0) return 0;
  @pool()
  {
    DString paths = dstring::temp();
    String all = ((String)data[:len]);
    sz start = 0;
    while (start <= all.len)
    {
      sz end = start;
      while (end < all.len && all[end] != '\n') end++;
      String line = all[start:end - start];
      while (line.len > 0 && is_uri_space(line[line.len - 1])) line = line[:line.len - 1];
      sz lead = 0;
      while (lead < line.len && (line[lead] == ' ' || line[lead] == '\t')) lead++;
      if (lead > 0) line = line[lead..];
      uri_line_append(line, &paths);
      if (end >= all.len) break;
      start = end + 1;
    }
    String list = paths.str_view();
    if (out != null && cap > 0 && (long)list.len <= cap) mem::copy(out, list.ptr, list.len);
    return (long)list.len;
  };
}
