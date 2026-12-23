module cub;
import std;

// text/uri-list (RFC 2483) parsing for file drops: one local path per line, CRLF or
// LF terminated, '#' comments and empty lines skipped, file:// URIs percent-decoded
// to UTF-8 paths. Non-file URIs and remote file hosts are ignored. Output is a
// NUL-separated list of paths (the same shape cub_dir_list returns).

// Appends the decoded path of one URI line, or nothing when the line is not a local
// file URI.
fn void uri_line_append(String line, DString* out)
{
  if (line.len < 7 || line[0] == '#') return;
  for (sz i = 0; i < line.len; i++)
  {
    if (line[i] == 0) return; // NUL cannot name a path
  }
  if (line[:7].compare_to_ignore_case("file://") != 0) return;
  sz pos = 7;
  sz auth_start = pos;
  while (pos < line.len && line[pos] != '/' && line[pos] != '?' && line[pos] != '#') pos++;
  String authority = line[auth_start:pos - auth_start];
  if (authority.len > 0 && authority.compare_to_ignore_case("localhost") != 0) return;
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
    if (c == '%' && i + 2 < raw.len && raw[i + 1].is_xdigit() && raw[i + 2].is_xdigit())
    {
      char decoded = (char)(((uint)raw[i + 1].from_hex() << 4) | (uint)raw[i + 2].from_hex());
      if (decoded == 0) { out.chop(before); return; }
      out.append(decoded);
      i += 3;
      continue;
    }
    out.append(c);
    i++;
  }
  if (out.len() == before) return;
  out.append_char(0);
}

// Scans all non-empty, non-comment lines. With require_all, returns false when any
// line is not a valid local file URI; returns whether any URI was appended.
fn bool uri_scan_list(String all, bool require_all, DString* out)
{
  bool has_uri = false;
  sz start = 0;
  while (start <= all.len)
  {
    sz end = start;
    while (end < all.len && all[end] != '\n') end++;
    String line = all[start:end - start].trim_right(" \t\r").trim_left(" \t");
    if (line.len > 0 && line[0] != '#')
    {
      sz before = out.len();
      uri_line_append(line, out);
      if (out.len() == before)
      {
        if (require_all) return false;
      }
      else
      {
        has_uri = true;
      }
    }
    if (end >= all.len) break;
    start = end + 1;
  }
  return has_uri;
}

// True when `data[:len]` has at least one local file:// URI and every non-empty,
// non-comment line is a valid local file:// URI. Used to gate text/plain drops.
fn bool uri_list_all_file_uris(char* data, long len)
{
  if (data == null || len <= 0) return false;
  @pool()
  {
    DString scratch = dstring::temp();
    return uri_scan_list((String)data[:len], true, &scratch);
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
    (void)uri_scan_list((String)data[:len], false, &paths);
    String list = paths.str_view();
    if (out != null && cap > 0 && (long)list.len <= cap) mem::copy(out, list.ptr, list.len);
    return (long)list.len;
  };
}
