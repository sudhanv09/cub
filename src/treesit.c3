module cub;
import std;
import std::time::clock;
import libc;

// Tree-sitter engine (0.5.0): runtime grammar loading, per-buffer syntax trees,
// incremental edits, 4 ms sliced parsing with 2 s total budget, embedded queries
// compiled pattern-by-pattern, predicate evaluation (#eq?, #any-of?, #lua-match?
// and their not- forms), visible-range highlighting spans, one-level injections,
// and node inspection helpers.

const ulong TS_SLICE_US_DEFAULT       = 4_000;
const ulong TS_TOTAL_BUDGET_US_DEFAULT = 2_000_000;
const sz TS_MAX_BYTES_DEFAULT         = 2 * 1024 * 1024;
const int TS_SYNTAX_PRIORITY          = -100;

const sz TS_QUERY_MAX_BYTES           = 1024 * 1024;
const uint TS_QUERY_MAX_PATTERNS      = 4096;
const uint TS_QUERY_MAX_CAPTURES      = 1024;
const uint TS_QUERY_MAX_DEPTH         = 100;
const sz TS_LUA_MATCH_MAX_TEXT        = 256;
const sz TS_MAX_GRAMMARS              = 64;
const uint TS_QUERY_MATCH_LIMIT       = 4096;

struct TsEmbeddedQuery
{
  String lang;
  char[] source;
}

const TsEmbeddedQuery[*] TS_HIGHLIGHT_QUERIES = {
  { "lua",             $embed("../queries/lua/highlights.scm") },
  { "c3",              $embed("../queries/c3/highlights.scm") },
  { "c",               $embed("../queries/c/highlights.scm") },
  { "json",            $embed("../queries/json/highlights.scm") },
  { "toml",            $embed("../queries/toml/highlights.scm") },
  { "yaml",            $embed("../queries/yaml/highlights.scm") },
  { "markdown",        $embed("../queries/markdown/highlights.scm") },
  { "markdown_inline", $embed("../queries/markdown_inline/highlights.scm") },
  { "python",          $embed("../queries/python/highlights.scm") },
  { "rust",            $embed("../queries/rust/highlights.scm") },
  { "go",              $embed("../queries/go/highlights.scm") },
};

const TsEmbeddedQuery[*] TS_INJECTION_QUERIES = {
  { "markdown",        $embed("../queries/markdown/injections.scm") },
};

struct TsLangAlias
{
  String name;
  String lang;
}

const TsLangAlias[*] TS_LANG_ALIASES = {
  { "py",      "python" },
  { "python3", "python" },
  { "rs",      "rust" },
  { "golang",  "go" },
  { "md",      "markdown" },
  { "yml",     "yaml" },
};

fn String ts_canonical_lang(String name)
{
  foreach (a : TS_LANG_ALIASES)
  {
    if (a.name == name) return a.lang;
  }
  return name;
}

struct TsBadPattern
{
  uint line;
  uint offset;
  CInt error_type;
  String snippet;
}

struct TsGrammar
{
  String name;
  bool failed;
  String fail_reason;      // "missing", "abi", "symbol", "parse"
  String path;             // loaded .so path
  String extra_path_used;  // extra path at time of lookup (for negative cache invalidation)
  void* handle;
  TSLanguage* lang;
  uint abi;
  TSQuery* hl_query;
  TSQuery* inj_query;
  int[] capture_faces;     // capture_id -> face_id (0 = unmapped)
  bool[] capture_is_layout;// capture_id -> true for @heading / @code / @emphasis / @strong
  bool has_layout_captures;
  TsBadPattern[] bad_patterns;
  String[] unknown_predicates;
  uint hl_pattern_count;
  uint hl_capture_count;
}

// Text in another language inside a buffer: fenced code, inline Markdown. The draw finds the
// visible ones, treesit_step parses them, and edits move them like the buffer's own tree.
struct TsInjection
{
  TsGrammar* grammar;
  TSTree* tree;            // null until the first parse; kept for its colours while `dirty`
  TsByteRange[] ranges;    // what to parse, never empty
  bool dirty;              // text or ranges changed since `tree` was parsed
  bool given_up;           // stopped at the budget; tried again after an edit and a pause
  ulong work_us;           // parse time so far while paused
  ulong seen_gen;          // TsBuf.gen when last drawn; only those of the current one are parsed
  ulong seen_pass;         // draw that last used it
}

const ulong TS_INJECTION_BUDGET_US = 500_000;
const sz TS_MAX_INJECTIONS = 512; // per buffer

// Per-buffer tree-sitter state, attached via TextBuf.ts.
// Invariant: while `parsing == true`, `tree` (the old_tree passed to the paused
// parser) MUST NOT be edited or freed. Any edit calls ts_parser_reset() and sets
// parsing = false before calling ts_tree_edit(tree, ...).
struct TsBuf
{
  TextBuf* text;
  long buf_id;
  TsGrammar* grammar;
  TSParser* parser;
  TSTree* tree;
  ulong gen;               // bumped whenever `tree` is replaced by a new parse result
  ulong edits_at_gen;      // text.edits when `tree` was last completed
  bool dirty;              // true when text changed since last completed parse
  bool parsing;            // true when parser holds a paused incremental parse
  bool too_large;          // true when text.len() > g_ts.max_bytes
  bool budget_exceeded;    // true when the last parse stopped at total budget
  bool budget_told;        // true once the budget message was shown for this buffer
  bool retry_armed;        // true when Lua should wait for a typing pause before retry
  ulong work_us;           // cumulative parse time for current pending parse
  ulong last_slice_us;
  ulong max_slice_us;
  uint parse_count;        // completed parses
  uint slice_count;        // total slices executed
  uint budget_drops;       // times parse stopped at budget
  String pending_msg;      // one-shot message to surface to Lua echo line
  bool has_msg;
  List{TsInjection*} injections;
  TSParser* inj_parser;
  TsInjection* inj_parsing;// the one inj_parser holds paused; same rule as for `parsing`
  ulong inj_pass;          // counts draws that looked for injections
  ulong inj_gen;           // bumped whenever an injection gets a new tree
  uint inj_parse_count;    // completed injection parses
  bool inj_retry;          // a given-up injection was edited: retry after a typing pause
  TsBuf* prev;
  TsBuf* next;
}

struct TsState
{
  TsGrammar*[TS_MAX_GRAMMARS] grammars;
  sz grammar_count;
  String extra_path;
  sz max_bytes;
  ulong slice_us;
  ulong total_budget_us;
  TsBuf* active_head;      // intrusive list of attached TsBufs
  TsBuf* step_cursor;      // next buffer for round-robin parsing
  bool inited;
  // Global face ids resolved by Lua for @heading, @emphasis, @strong, @code and syntax_*
  int[23] face_ids;        // indexed by TsCaptureKind
  bool faces_ready;
  uint face_gen;
  ulong span_gen;          // bumped on attach/detach so cached view spans never outlive a mode change
  ulong query_bytes;       // total bytes covered by highlight queries (tests/diagnostics)
  uint query_ranges;       // number of highlight query ranges run
  // One-shot global message queue (from grammar load, config, etc.)
  String last_msg;
  bool has_last_msg;
  bool warned_relative;
}

const sz TS_CAP_COMMENT      = 0;
const sz TS_CAP_DOC_COMMENT  = 1;
const sz TS_CAP_KEYWORD      = 2;
const sz TS_CAP_STRING       = 3;
const sz TS_CAP_ESCAPE       = 4;
const sz TS_CAP_NUMBER       = 5;
const sz TS_CAP_CONSTANT     = 6;
const sz TS_CAP_FUNCTION     = 7;
const sz TS_CAP_BUILTIN      = 8;
const sz TS_CAP_TYPE         = 9;
const sz TS_CAP_VARIABLE     = 10;
const sz TS_CAP_PARAMETER    = 11;
const sz TS_CAP_PROPERTY     = 12;
const sz TS_CAP_OPERATOR     = 13;
const sz TS_CAP_PUNCTUATION  = 14;
const sz TS_CAP_MODULE       = 15;
const sz TS_CAP_ATTRIBUTE    = 16;
const sz TS_CAP_TAG          = 17;
const sz TS_CAP_LABEL        = 18;
const sz TS_CAP_HEADING      = 19;
const sz TS_CAP_EMPHASIS     = 20;
const sz TS_CAP_STRONG       = 21;
const sz TS_CAP_CODE         = 22;

const String[23] TS_CAP_NAMES = {
  "comment", "doc_comment", "keyword", "string", "escape", "number",
  "constant", "function", "builtin", "type", "variable", "parameter",
  "property", "operator", "punctuation", "module", "attribute", "tag", "label",
  "heading", "emphasis", "strong", "code",
};

TsState g_ts;

fn TsState* ts_state()
{
  if (!g_ts.inited)
  {
    g_ts.max_bytes = TS_MAX_BYTES_DEFAULT;
    g_ts.slice_us = TS_SLICE_US_DEFAULT;
    g_ts.total_budget_us = TS_TOTAL_BUDGET_US_DEFAULT;
    g_ts.inited = true;
  }
  return &g_ts;
}

fn ulong ts_now_us() @inline
{
  return (ulong)clock::now() / 1000;
}

fn void ts_set_msg(TsBuf* tb, String msg)
{
  if (tb != null)
  {
    if (tb.pending_msg.len > 0) free(tb.pending_msg);
    tb.pending_msg = msg.copy(mem);
    tb.has_msg = true;
    return;
  }
  TsState* st = ts_state();
  if (st.last_msg.len > 0) free(st.last_msg);
  st.last_msg = msg.copy(mem);
  st.has_last_msg = true;
}

// ---------------------------------------------------------------------------
// Query source helpers (embedded lookup, pattern splitting, depth check)
// ---------------------------------------------------------------------------

fn String ts_find_embedded_query(String lang, bool injections)
{
  if (injections)
  {
    foreach (q : TS_INJECTION_QUERIES)
    {
      if (q.lang == lang) return (String)q.source;
    }
    return "";
  }
  foreach (q : TS_HIGHLIGHT_QUERIES)
  {
    if (q.lang == lang) return (String)q.source;
  }
  return "";
}

fn uint ts_count_lines_up_to(String src, sz off)
{
  uint line = 1;
  sz end = off < src.len ? off : src.len;
  for (sz i = 0; i < end; i++)
  {
    if (src[i] == '\n') line += 1;
  }
  return line;
}

fn String ts_snippet_at(String src, sz off)
{
  if (off >= src.len) return "";
  sz end = off;
  while (end < src.len && src[end] != '\n' && end - off < 64) end += 1;
  return src[off:end - off];
}

// Returns true if query nesting depth stays within TS_QUERY_MAX_DEPTH.
fn bool ts_query_check_depth(String src)
{
  if (src.len > TS_QUERY_MAX_BYTES) return false;
  uint depth = 0;
  bool in_str = false;
  bool in_comment = false;
  for (sz i = 0; i < src.len; i++)
  {
    char c = src[i];
    if (in_comment)
    {
      if (c == '\n') in_comment = false;
      continue;
    }
    if (in_str)
    {
      if (c == '\\' && i + 1 < src.len)
      {
        i += 1;
      }
      else if (c == '"')
      {
        in_str = false;
      }
      continue;
    }
    if (c == ';')
    {
      in_comment = true;
    }
    else if (c == '"')
    {
      in_str = true;
    }
    else if (c == '(' || c == '[')
    {
      depth += 1;
      if (depth > TS_QUERY_MAX_DEPTH) return false;
    }
    else if (c == ')' || c == ']')
    {
      if (depth > 0) depth -= 1;
    }
  }
  return true;
}

// Splits a query source into top-level S-expression forms (each pattern).
struct TsPatternSlice
{
  sz start;
  sz end;
}

fn void ts_split_patterns(String src, List{TsPatternSlice}* out)
{
  sz i = 0;
  while (i < src.len)
  {
    // Skip whitespace and comments
    while (i < src.len)
    {
      char c = src[i];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n')
      {
        i += 1;
      }
      else if (c == ';')
      {
        while (i < src.len && src[i] != '\n') i += 1;
      }
      else
      {
        break;
      }
    }
    if (i >= src.len) break;
    sz start = i;
    int depth = 0;
    bool in_str = false;
    bool in_comment = false;
    while (i < src.len)
    {
      char c = src[i];
      if (in_comment)
      {
        if (c == '\n') in_comment = false;
        i += 1;
        continue;
      }
      if (in_str)
      {
        if (c == '\\' && i + 1 < src.len)
        {
          i += 2;
          continue;
        }
        if (c == '"') in_str = false;
        i += 1;
        continue;
      }
      if (c == ';')
      {
        in_comment = true;
        i += 1;
        continue;
      }
      if (c == '"')
      {
        in_str = true;
        i += 1;
        continue;
      }
      if (c == '(' || c == '[')
      {
        depth += 1;
      }
      else if (c == ')' || c == ']')
      {
        depth -= 1;
        if (depth == 0)
        {
          i += 1;
          break;
        }
        if (depth < 0)
        {
          i += 1;
          break;
        }
      }
      else if (depth == 0 && (c == ' ' || c == '\t' || c == '\r' || c == '\n'))
      {
        break;
      }
      i += 1;
    }
    if (i > start)
    {
      // Attach any trailing capture names (@foo, @foo.bar) that belong to this pattern.
      while (i < src.len)
      {
        sz ws = i;
        while (ws < src.len && (src[ws] == ' ' || src[ws] == '\t' || src[ws] == '\r' || src[ws] == '\n')) ws += 1;
        if (ws < src.len && src[ws] == '@')
        {
          i = ws + 1;
          while (i < src.len)
          {
            char ch = src[i];
            if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '(' || ch == ')' || ch == '[' || ch == ']' || ch == ';') break;
            i += 1;
          }
        }
        else
        {
          break;
        }
      }
      out.push({ start, i });
    }
  }
}

// Compiles a query; on error, falls back to pattern-by-pattern compilation,
// skipping bad patterns and recording them in `bad_out`.
fn TSQuery* ts_compile_query(TSLanguage* lang, String src, List{TsBadPattern}* bad_out)
{
  if (src.len == 0 || !ts_query_check_depth(src)) return null;

  uint err_off = 0;
  CInt err_type = 0;
  TSQuery* q = ts_query_new(lang, src.ptr, (uint)src.len, &err_off, &err_type);
  if (q != null)
  {
    if (ts_query_pattern_count(q) > TS_QUERY_MAX_PATTERNS
      || ts_query_capture_count(q) > TS_QUERY_MAX_CAPTURES)
    {
      ts_query_delete(q);
      return null;
    }
    return q;
  }

  // Fallback: test each top-level pattern individually.
  List{TsPatternSlice} parts;
  parts.init(mem);
  defer parts.free();
  ts_split_patterns(src, &parts);

  DString good;
  good.init(mem);
  defer good.free();

  uint kept = 0;
  foreach (p : parts)
  {
    if (kept >= TS_QUERY_MAX_PATTERNS) break;
    String slice = src[p.start:p.end - p.start];
    uint pe = 0;
    CInt pt = 0;
    TSQuery* pq = ts_query_new(lang, slice.ptr, (uint)slice.len, &pe, &pt);
    if (pq != null)
    {
      ts_query_delete(pq);
      good.append(slice);
      good.append_char('\n');
      kept += 1;
    }
    else if (bad_out != null)
    {
      sz abs_off = p.start + (sz)pe;
      TsBadPattern bp = {
        .line = ts_count_lines_up_to(src, abs_off),
        .offset = (uint)abs_off,
        .error_type = pt,
        .snippet = ts_snippet_at(src, p.start).copy(mem),
      };
      bad_out.push(bp);
    }
  }
  if (kept == 0) return null;
  String gs = good.str_view();
  TSQuery* res = ts_query_new(lang, gs.ptr, (uint)gs.len, &err_off, &err_type);
  if (res != null && (ts_query_pattern_count(res) > TS_QUERY_MAX_PATTERNS
    || ts_query_capture_count(res) > TS_QUERY_MAX_CAPTURES))
  {
    ts_query_delete(res);
    return null;
  }
  return res;
}

// ---------------------------------------------------------------------------
// Capture -> face mapping
// ---------------------------------------------------------------------------

fn int ts_cap_index_for_name(String name)
{
  String base = name;
  foreach (i, c : name)
  {
    if (c == '.')
    {
      base = name[:i];
      break;
    }
  }
  foreach (i, n : TS_CAP_NAMES)
  {
    if (base == n) return (int)i;
  }
  return -1;
}

fn void ts_grammar_update_faces(TsGrammar* g)
{
  TsState* st = ts_state();
  if (g.hl_query == null) return;
  uint n = ts_query_capture_count(g.hl_query);
  if (g.capture_faces.len != (sz)n)
  {
    if (g.capture_faces.len > 0) free(g.capture_faces);
    if (g.capture_is_layout.len > 0) free(g.capture_is_layout);
    g.capture_faces = n > 0 ? mem::new_array(int, n) : {};
    g.capture_is_layout = n > 0 ? mem::new_array(bool, n) : {};
  }
  bool any_layout = false;
  for (uint i = 0; i < n; i++)
  {
    uint len = 0;
    char* ptr = ts_query_capture_name_for_id(g.hl_query, i, &len);
    String name = (String)ptr[:len];
    int idx = ts_cap_index_for_name(name);
    if (idx >= 0)
    {
      g.capture_faces[i] = st.face_ids[idx];
      bool is_lay = (idx == (int)TS_CAP_HEADING || idx == (int)TS_CAP_CODE
        || idx == (int)TS_CAP_EMPHASIS || idx == (int)TS_CAP_STRONG);
      g.capture_is_layout[i] = is_lay;
      if (is_lay) any_layout = true;
    }
    else
    {
      g.capture_faces[i] = 0;
      g.capture_is_layout[i] = false;
    }
  }
  g.has_layout_captures = any_layout;
}

fn void ts_update_all_grammar_faces()
{
  TsState* st = ts_state();
  for (sz i = 0; i < st.grammar_count; i++)
  {
    if (st.grammars[i] != null && st.grammars[i].hl_query != null)
    {
      ts_grammar_update_faces(st.grammars[i]);
    }
  }
}

fn bool ts_predicate_known(String name)
{
  return name == "eq?" || name == "any-of?" || name == "lua-match?"
      || name == "not-eq?" || name == "not-any-of?" || name == "not-lua-match?";
}

fn void ts_collect_unknown_predicates(TsGrammar* g)
{
  if (g.hl_query == null) return;
  List{String} unknown;
  unknown.init(mem);
  defer unknown.free();

  uint patterns = ts_query_pattern_count(g.hl_query);
  for (uint p = 0; p < patterns; p++)
  {
    uint steps = 0;
    TSQueryPredicateStep* step = ts_query_predicates_for_pattern(g.hl_query, p, &steps);
    bool expect_name = true;
    for (uint i = 0; i < steps; i++)
    {
      if (step[i].type == TS_QUERY_PREDICATE_STEP_TYPE_DONE)
      {
        expect_name = true;
        continue;
      }
      if (!expect_name) continue;
      expect_name = false;
      if (step[i].type != TS_QUERY_PREDICATE_STEP_TYPE_STRING) continue;
      uint len = 0;
      char* ptr = ts_query_string_value_for_id(g.hl_query, step[i].value_id, &len);
      String name = (String)ptr[:len];
      if (!ts_predicate_known(name))
      {
        bool dup = false;
        foreach (u : unknown)
        {
          if (u == name) { dup = true; break; }
        }
        if (!dup) unknown.push(name.copy(mem));
      }
    }
  }
  if (unknown.len() > 0)
  {
    g.unknown_predicates = mem::new_array(String, unknown.len());
    foreach (i, u : unknown) g.unknown_predicates[i] = u;
  }
}

// ---------------------------------------------------------------------------
// Grammar loading
// ---------------------------------------------------------------------------

alias TsLangFn = fn TSLanguage*();

fn bool ts_try_open_grammar(String dir, String file_name, String sym_name,
                            void** handle_out, TSLanguage** lang_out, String* path_out,
                            String* fail_reason_out)
{
  String[6] suffixes = { "", ".15", ".14", ".16", ".13", ".0" };
  foreach (suffix : suffixes)
  {
    @pool()
    {
      String path = string::tformat("%s/libtree-sitter-%s.so%s", dir, file_name, suffix);
      void* handle = libc::dlopen(path.zstr_tcopy(), libc::RTLD_NOW | libc::RTLD_LOCAL);
      if (handle == null) continue;
      String symbol = string::tformat("tree_sitter_%s", sym_name);
      void* proc = libc::dlsym(handle, symbol.zstr_tcopy());
      if (proc == null)
      {
        (void)libc::dlclose(handle);
        *fail_reason_out = "symbol";
        *path_out = path.copy(mem);
        return false;
      }
      TsLangFn get_lang = (TsLangFn)proc;
      TSLanguage* lang = get_lang();
      if (lang == null)
      {
        (void)libc::dlclose(handle);
        *fail_reason_out = "symbol";
        *path_out = path.copy(mem);
        return false;
      }
      uint abi = ts_language_abi_version(lang);
      if (abi < (uint)TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION || abi > (uint)TREE_SITTER_LANGUAGE_VERSION)
      {
        (void)libc::dlclose(handle);
        *fail_reason_out = "abi";
        *path_out = path.copy(mem);
        return false;
      }
      *handle_out = handle;
      *lang_out = lang;
      *path_out = path.copy(mem);
      return true;
    };
  }
  return false;
}

fn bool ts_grammar_file_exists(String name)
{
  String alt_name = "";
  @pool()
  {
    bool has_us = false;
    foreach (c : name) if (c == '_') { has_us = true; break; }
    if (has_us)
    {
      char[] buf = mem::temp_array(char, name.len);
      foreach (i, c : name) buf[i] = c == '_' ? '-' : c;
      alt_name = (String)buf;
    }

    String[4] dirs;
    int nd = 0;
    TsState* st = ts_state();
    if (st.extra_path.len > 0) dirs[nd++] = st.extra_path;
    ZString xdg = libc::getenv("XDG_DATA_HOME");
    if (xdg != null && xdg.str_view().len > 0)
    {
      dirs[nd++] = string::tformat("%s/cub/grammars", xdg.str_view());
    }
    ZString home = libc::getenv("HOME");
    if (home != null && home.str_view().len > 0)
    {
      dirs[nd++] = string::tformat("%s/.local/share/cub/grammars", home.str_view());
    }
    dirs[nd++] = "/usr/lib64";

    String[6] suffixes = { "", ".15", ".14", ".16", ".13", ".0" };
    foreach (dir : dirs[:nd])
    {
      foreach (suffix : suffixes)
      {
        String path = string::tformat("%s/libtree-sitter-%s.so%s", dir, name, suffix);
        CInt is_dir, mode;
        long size, mtime;
        if (cub_fs_stat(path.zstr_tcopy(), &is_dir, &mode, &size, &mtime) == 0) return true;
        if (alt_name.len > 0)
        {
          String alt_path = string::tformat("%s/libtree-sitter-%s.so%s", dir, alt_name, suffix);
          if (cub_fs_stat(alt_path.zstr_tcopy(), &is_dir, &mode, &size, &mtime) == 0) return true;
        }
      }
    }
  };
  return false;
}

fn TsGrammar* ts_find_grammar_cached(String name)
{
  TsState* st = ts_state();
  for (sz i = 0; i < st.grammar_count; i++)
  {
    TsGrammar* g = st.grammars[i];
    if (g != null && g.name == name) return g;
  }
  return null;
}

fn void ts_grammar_free(TsGrammar* g)
{
  if (g == null) return;
  if (g.hl_query != null) ts_query_delete(g.hl_query);
  if (g.inj_query != null) ts_query_delete(g.inj_query);
  if (g.handle != null) (void)libc::dlclose(g.handle);
  if (g.name.len > 0) free(g.name);
  if (g.path.len > 0) free(g.path);
  if (g.extra_path_used.len > 0) free(g.extra_path_used);
  if (g.capture_faces.len > 0) free(g.capture_faces);
  if (g.capture_is_layout.len > 0) free(g.capture_is_layout);
  foreach (bp : g.bad_patterns)
  {
    if (bp.snippet.len > 0) free(bp.snippet);
  }
  if (g.bad_patterns.len > 0) free(g.bad_patterns);
  foreach (u : g.unknown_predicates)
  {
    if (u.len > 0) free(u);
  }
  if (g.unknown_predicates.len > 0) free(g.unknown_predicates);
  free(g);
}

// Expands a leading "~" of a grammar directory; false (with one message) for relative ones.
fn bool ts_dir_valid(TsState* st, String raw, String* out)
{
  String dir = raw;
  if (dir.len > 0 && dir[0] == '~' && (dir.len == 1 || dir[1] == '/'))
  {
    ZString home = libc::getenv("HOME");
    if (home == null || home.str_view().len == 0) return false;
    String h = home.str_view();
    dir = dir.len == 1 ? h : string::tformat("%s%s", h, dir[1..]);
  }
  if (dir.len == 0 || dir[0] != '/')
  {
    if (!st.warned_relative)
    {
      st.warned_relative = true;
      ts_set_msg(null, string::tformat("treesit: ignoring relative grammar directory '%s'", raw));
    }
    return false;
  }
  *out = dir;
  return true;
}

// Loads a grammar (cached). Search order:
//   1. treesit_extra_load_path (g_ts.extra_path)
//   2. $XDG_DATA_HOME/cub/grammars (or $HOME/.local/share/cub/grammars)
//   3. /usr/lib64
fn TsGrammar* ts_load_grammar_impl(String raw_name, bool retry_failed, bool fence)
{
  if (raw_name.len == 0) return null;
  String name = ts_canonical_lang(raw_name);
  TsState* st = ts_state();
  TsGrammar* existing = ts_find_grammar_cached(name);
  if (existing != null)
  {
    if (!existing.failed) return existing;
    // Re-check failed entries on an explicit attach or when extra_path changed.
    if (!retry_failed && existing.extra_path_used == st.extra_path) return existing;
    // Drop stale negative entry and try again.
    for (sz i = 0; i < st.grammar_count; i++)
    {
      if (st.grammars[i] == existing)
      {
        st.grammars[i] = st.grammars[st.grammar_count - 1];
        st.grammars[st.grammar_count - 1] = null;
        st.grammar_count -= 1;
        break;
      }
    }
    ts_grammar_free(existing);
  }

  if (fence && ts_find_embedded_query(name, false).len == 0 && !ts_grammar_file_exists(name)) return null;
  if (st.grammar_count >= TS_MAX_GRAMMARS) return null;

  TsGrammar* g = mem::new(TsGrammar);
  g.name = name.copy(mem);
  g.extra_path_used = st.extra_path.len > 0 ? st.extra_path.copy(mem) : "";

  String file_name = name;
  String alt_name = "";
  @pool()
  {
    // Convert markdown_inline -> markdown-inline as alternate filename.
    bool has_us = false;
    foreach (c : name) if (c == '_') { has_us = true; break; }
    if (has_us)
    {
      char[] buf = mem::temp_array(char, name.len);
      foreach (i, c : name) buf[i] = c == '_' ? '-' : c;
      alt_name = (String)buf;
    }

    String[4] dirs;
    int nd = 0;
    String ndir;
    if (st.extra_path.len > 0 && ts_dir_valid(st, st.extra_path, &ndir)) dirs[nd++] = ndir;
    ZString xdg = libc::getenv("XDG_DATA_HOME");
    if (xdg != null && xdg.str_view().len > 0 && ts_dir_valid(st, xdg.str_view(), &ndir))
    {
      dirs[nd++] = string::tformat("%s/cub/grammars", ndir);
    }
    ZString home = libc::getenv("HOME");
    if (home != null && home.str_view().len > 0 && ts_dir_valid(st, home.str_view(), &ndir))
    {
      dirs[nd++] = string::tformat("%s/.local/share/cub/grammars", ndir);
    }
    dirs[nd++] = "/usr/lib64";

    String fail_reason = "missing";
    String found_path = "";
    void* handle = null;
    TSLanguage* lang = null;
    bool ok = false;
    foreach (dir : dirs[:nd])
    {
      ok = ts_try_open_grammar(dir, file_name, name, &handle, &lang, &found_path, &fail_reason);
      if (!ok && alt_name.len > 0 && fail_reason == "missing")
      {
        ok = ts_try_open_grammar(dir, alt_name, name, &handle, &lang, &found_path, &fail_reason);
      }
      if (ok || fail_reason != "missing") break;
    }

    if (!ok)
    {
      g.path = found_path;
      if (fence)
      {
        // Fence names must not fill the grammar table with failures.
        ts_grammar_free(g);
        return null;
      }
      g.failed = true;
      g.fail_reason = fail_reason;
      st.grammars[st.grammar_count++] = g;
      return g;
    }

    g.handle = handle;
    g.lang = lang;
    g.path = found_path;
    g.abi = ts_language_abi_version(lang);

    String hl_src = ts_find_embedded_query(name, false);
    if (hl_src.len > 0)
    {
      List{TsBadPattern} bad;
      bad.init(mem);
      defer bad.free();
      g.hl_query = ts_compile_query(lang, hl_src, &bad);
      if (bad.len() > 0)
      {
        g.bad_patterns = mem::new_array(TsBadPattern, bad.len());
        foreach (i, b : bad) g.bad_patterns[i] = b;
      }
      if (g.hl_query != null)
      {
        g.hl_pattern_count = ts_query_pattern_count(g.hl_query);
        g.hl_capture_count = ts_query_capture_count(g.hl_query);
        ts_grammar_update_faces(g);
        ts_collect_unknown_predicates(g);
      }
    }

    String inj_src = ts_find_embedded_query(name, true);
    if (inj_src.len > 0)
    {
      g.inj_query = ts_compile_query(lang, inj_src, null);
    }
  };

  st.grammars[st.grammar_count++] = g;
  return g;
}

fn TsGrammar* ts_load_grammar(String name, bool retry_failed) => ts_load_grammar_impl(name, retry_failed, false);

fn TsGrammar* ts_load_grammar_for_fence(String name) => ts_load_grammar_impl(name, false, true);

fn void ts_reset_all()
{
  TsState* st = ts_state();
  while (st.active_head != null)
  {
    ts_buf_detach(st.active_head.text);
  }
  for (sz i = 0; i < st.grammar_count; i++)
  {
    ts_grammar_free(st.grammars[i]);
    st.grammars[i] = null;
  }
  st.grammar_count = 0;
  if (st.extra_path.len > 0) free(st.extra_path);
  st.extra_path = "";
  if (st.last_msg.len > 0) free(st.last_msg);
  st.last_msg = "";
  st.has_last_msg = false;
  st.max_bytes = TS_MAX_BYTES_DEFAULT;
  st.slice_us = TS_SLICE_US_DEFAULT;
  st.total_budget_us = TS_TOTAL_BUDGET_US_DEFAULT;
  st.warned_relative = false;
}

// ---------------------------------------------------------------------------
// Rope TSInput reader (zero-copy direct leaf access)
// ---------------------------------------------------------------------------

struct TsRopeInput
{
  TextBuf* text;
  ChunkIter iter;
  uint next_byte;
  bool iter_valid;
}

fn char* ts_rope_read(void* payload, uint byte_index, TSPoint position, uint* bytes_read)
{
  (void)position;
  TsRopeInput* ri = (TsRopeInput*)payload;
  sz total = ri.text.len();
  if ((sz)byte_index >= total)
  {
    *bytes_read = 0;
    return null;
  }
  if (!ri.iter_valid || byte_index != ri.next_byte)
  {
    ri.iter = ri.text.iter_from((sz)byte_index);
    ri.iter_valid = true;
  }
  char[] chunk = ri.iter.next();
  if (chunk.len == 0)
  {
    *bytes_read = 0;
    ri.iter_valid = false;
    return null;
  }
  ri.next_byte = byte_index + (uint)chunk.len;
  *bytes_read = (uint)chunk.len;
  return chunk.ptr;
}

fn TSInput ts_make_rope_input(TsRopeInput* ri)
{
  TSInput input;
  input.payload = ri;
  input.read = &ts_rope_read;
  input.encoding = TS_INPUT_ENCODING_UTF8;
  input.decode = null;
  return input;
}

// ---------------------------------------------------------------------------
// Progress callback for sliced parsing and total budget
// ---------------------------------------------------------------------------

struct TsProgressCtx
{
  ulong start_us;
  ulong slice_us;
  ulong prior_work_us;
  ulong total_budget_us;
  bool hit_total_budget;
}

fn bool ts_progress_cb(TSParseState* state)
{
  TsProgressCtx* ctx = (TsProgressCtx*)state.payload;
  ulong elapsed = ts_now_us() - ctx.start_us;
  if (ctx.prior_work_us + elapsed >= ctx.total_budget_us)
  {
    ctx.hit_total_budget = true;
    return true;
  }
  if (ctx.slice_us > 0 && elapsed >= ctx.slice_us)
  {
    return true;
  }
  return false;
}

// One slice of a parse; null when it paused or (`over_budget`) used up `budget_us`.
fn TSTree* ts_run_slice(TSParser* parser, TSTree* old_tree, TextBuf* text, ulong slice_us,
                        ulong prior_us, ulong budget_us, ulong* elapsed_us, bool* over_budget)
{
  TsRopeInput ri = { .text = text };
  TsProgressCtx ctx = {
    .start_us = ts_now_us(),
    .slice_us = slice_us,
    .prior_work_us = prior_us,
    .total_budget_us = budget_us,
  };
  TSParseOptions opts = { .payload = &ctx, .progress_callback = &ts_progress_cb };
  TSTree* tree = ts_parser_parse_with_options(parser, old_tree, ts_make_rope_input(&ri), opts);
  *elapsed_us = ts_now_us() - ctx.start_us;
  *over_budget = ctx.hit_total_budget;
  return tree;
}

// ---------------------------------------------------------------------------
// Injections: cached trees, moved by edits
// ---------------------------------------------------------------------------

fn void ts_injection_cancel(TsBuf* tb)
{
  if (tb.inj_parsing == null) return;
  ts_parser_reset(tb.inj_parser);
  tb.inj_parsing.work_us = 0;
  tb.inj_parsing = null;
}

fn void ts_injection_free(TsInjection* inj)
{
  if (inj.tree != null) ts_tree_delete(inj.tree);
  free(inj.ranges);
  free(inj);
}

fn void ts_injections_clear(TsBuf* tb)
{
  ts_injection_cancel(tb);
  foreach (inj : tb.injections.array_view()) ts_injection_free(inj);
  tb.injections.clear();
  tb.inj_retry = false;
}

// Where byte `pos` is after the edit.
fn sz ts_moved_byte(sz pos, TSInputEdit* edit)
{
  if (pos <= (sz)edit.start_byte) return pos;
  if (pos >= (sz)edit.old_end_byte) return pos - (sz)edit.old_end_byte + (sz)edit.new_end_byte;
  return (sz)edit.start_byte;
}

fn void ts_injections_edit(TsBuf* tb, TSInputEdit* edit)
{
  ts_injection_cancel(tb);
  foreach (inj : tb.injections.array_view())
  {
    sz start = inj.ranges[0].start;
    if ((sz)edit.start_byte > inj.ranges[^1].end) continue;
    if (inj.tree != null) ts_tree_edit(inj.tree, edit);
    foreach (&r : inj.ranges)
    {
      r.start = ts_moved_byte(r.start, edit);
      r.end = ts_moved_byte(r.end, edit);
    }
    if ((sz)edit.old_end_byte < start) continue;
    inj.dirty = true;
    if (inj.given_up) tb.inj_retry = true;
  }
}

fn bool ts_same_ranges(TsByteRange[] a, TsByteRange[] b)
{
  if (a.len != b.len) return false;
  foreach (i, r : a) if (r.start != b[i].start || r.end != b[i].end) return false;
  return true;
}

// The injection of `grammar` on `ranges`: the one with these ranges, else an overlapping one
// this draw has not used (its text was edited), else a new one. Null when all places are taken
// by injections that are still on screen.
fn TsInjection* ts_injection_for(TsBuf* tb, TsGrammar* grammar, TsByteRange[] ranges)
{
  TsInjection* found = null;
  foreach (inj : tb.injections.array_view())
  {
    if (inj.grammar != grammar) continue;
    if (ts_same_ranges(inj.ranges, ranges))
    {
      found = inj;
      break;
    }
    if (found == null && inj.seen_pass != tb.inj_pass
      && inj.ranges[0].start < ranges[^1].end && ranges[0].start < inj.ranges[^1].end)
    {
      found = inj;
    }
  }
  if (found == null)
  {
    if (tb.injections.len() >= TS_MAX_INJECTIONS)
    {
      sz oldest = 0;
      foreach (i, inj : tb.injections.array_view())
      {
        if (inj.seen_pass < tb.injections[oldest].seen_pass) oldest = i;
      }
      TsInjection* old = tb.injections[oldest];
      if (old.seen_gen == tb.gen) return null;
      if (tb.inj_parsing == old) ts_injection_cancel(tb);
      ts_injection_free(old);
      tb.injections.remove_at(oldest);
    }
    found = mem::new(TsInjection);
    found.grammar = grammar;
    tb.injections.push(found);
  }
  if (!ts_same_ranges(found.ranges, ranges))
  {
    if (tb.inj_parsing == found) ts_injection_cancel(tb);
    free(found.ranges);
    found.ranges = mem::new_array(TsByteRange, ranges.len);
    found.ranges[..] = ranges[..];
    found.dirty = true;
  }
  found.seen_gen = tb.gen;
  found.seen_pass = tb.inj_pass;
  return found;
}

fn TsInjection* ts_next_injection(TsBuf* tb)
{
  if (tb.inj_parsing != null) return tb.inj_parsing;
  foreach (inj : tb.injections.array_view())
  {
    if (inj.dirty && !inj.given_up && inj.seen_gen == tb.gen) return inj;
  }
  return null;
}

fn void ts_parse_slice_injection(TsBuf* tb, TsInjection* inj, ulong slice_us)
{
  TsState* st = ts_state();
  if (tb.inj_parsing == null)
  {
    if (tb.inj_parser == null) tb.inj_parser = ts_parser_new();
    TSRange[] ranges = mem::new_array(TSRange, inj.ranges.len);
    defer free(ranges);
    foreach (i, r : inj.ranges) ranges[i] = ts_make_range(tb.text, r);
    if (!ts_parser_set_language(tb.inj_parser, inj.grammar.lang)
      || !ts_parser_set_included_ranges(tb.inj_parser, ranges.ptr, (uint)ranges.len))
    {
      inj.dirty = false;
      return;
    }
  }

  ulong budget = st.total_budget_us < TS_INJECTION_BUDGET_US ? st.total_budget_us : TS_INJECTION_BUDGET_US;
  ulong elapsed;
  bool over;
  TSTree* tree = ts_run_slice(tb.inj_parser, inj.tree, tb.text, slice_us, inj.work_us, budget, &elapsed, &over);
  tb.last_slice_us = elapsed;
  if (elapsed > tb.max_slice_us) tb.max_slice_us = elapsed;
  tb.slice_count += 1;
  if (tree == null && !over)
  {
    tb.inj_parsing = inj;
    inj.work_us += elapsed;
    return;
  }

  tb.inj_parsing = null;
  inj.work_us = 0;
  inj.dirty = false;
  if (tree == null)
  {
    ts_parser_reset(tb.inj_parser);
    inj.given_up = true;
    return;
  }
  if (inj.tree != null) ts_tree_delete(inj.tree);
  inj.tree = tree;
  tb.inj_gen += 1;
  tb.inj_parse_count += 1;
  ui_state().redraw = true;
}

// ---------------------------------------------------------------------------
// Active list management
// ---------------------------------------------------------------------------

fn void ts_list_add(TsBuf* tb)
{
  TsState* st = ts_state();
  tb.prev = null;
  tb.next = st.active_head;
  if (st.active_head != null) st.active_head.prev = tb;
  st.active_head = tb;
}

fn void ts_list_remove(TsBuf* tb)
{
  TsState* st = ts_state();
  if (tb.prev != null)
  {
    tb.prev.next = tb.next;
  }
  else if (st.active_head == tb)
  {
    st.active_head = tb.next;
  }
  if (tb.next != null) tb.next.prev = tb.prev;
  if (st.step_cursor == tb)
  {
    st.step_cursor = tb.next != null ? tb.next : (st.active_head != tb ? st.active_head : null);
  }
  tb.prev = null;
  tb.next = null;
}

// ---------------------------------------------------------------------------
// TextBuf edit hooks (called from src/rope.c3 only when self.ts != null)
// ---------------------------------------------------------------------------

fn TSPoint ts_advance_point(TSPoint start, char[] text)
{
  uint nl = 0;
  sz last_nl = 0;
  for (sz i = 0; i < text.len; i++)
  {
    if (text[i] == '\n')
    {
      nl += 1;
      last_nl = i;
    }
  }
  if (nl == 0)
  {
    return { start.row, start.column + (uint)text.len };
  }
  return { start.row + nl, (uint)(text.len - last_nl - 1) };
}

fn void ts_cancel_pending(TsBuf* tb)
{
  if (tb.parsing)
  {
    if (tb.parser != null) ts_parser_reset(tb.parser);
    tb.parsing = false;
  }
}

fn bool ts_len_over_limit(TsState* st, sz len) @inline
{
  return st.max_bytes == 0 || len > st.max_bytes || len > (sz)uint::max;
}

fn void ts_drop_tree(TsBuf* tb)
{
  ts_injections_clear(tb);
  if (tb.tree != null)
  {
    ts_tree_delete(tb.tree);
    tb.tree = null;
    tb.gen += 1;
  }
}

// Re-evaluates one attached buffer after treesit_max_bytes changed.
fn void ts_apply_limit(TsBuf* tb)
{
  TsState* st = ts_state();
  if (ts_len_over_limit(st, tb.text.len()))
  {
    ts_cancel_pending(tb);
    bool had_tree = tb.tree != null;
    ts_drop_tree(tb);
    if (!tb.too_large)
    {
      tb.too_large = true;
      if (st.max_bytes > 0) { ts_set_msg(tb, "treesit: buffer exceeds treesit_max_bytes; syntax highlighting disabled"); }
    }
    tb.dirty = false;
    tb.work_us = 0;
    if (had_tree) ui_state().redraw = true;
  }
  else if (tb.too_large)
  {
    tb.too_large = false;
    tb.dirty = tb.grammar != null && !tb.grammar.failed;
    tb.work_us = 0;
    ui_state().redraw = true;
  }
}

fn void ts_on_insert(TextBuf* text, sz byte_pos, char[] inserted)
{
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || inserted.len == 0) return;
  if (tb.grammar == null || tb.grammar.failed) return;

  ts_cancel_pending(tb);

  sz new_len = text.len() + inserted.len;
  TsState* st = ts_state();
  if (ts_len_over_limit(st, new_len))
  {
    ts_drop_tree(tb);
    if (!tb.too_large)
    {
      tb.too_large = true;
      if (st.max_bytes > 0) { ts_set_msg(tb, "treesit: buffer exceeds treesit_max_bytes; syntax highlighting disabled"); }
    }
    tb.dirty = false;
    tb.work_us = 0;
    return;
  }
  tb.too_large = false;

  if (tb.tree != null)
  {
    LineCol lc = text.byte_to_line_col(byte_pos);
    TSPoint start_pt = { (uint)lc.line, (uint)lc.col };
    TSPoint new_end_pt = ts_advance_point(start_pt, inserted);
    TSInputEdit edit = {
      .start_byte = (uint)byte_pos,
      .old_end_byte = (uint)byte_pos,
      .new_end_byte = (uint)(byte_pos + inserted.len),
      .start_point = start_pt,
      .old_end_point = start_pt,
      .new_end_point = new_end_pt,
    };
    ts_tree_edit(tb.tree, &edit);
    ts_injections_edit(tb, &edit);
  }

  tb.work_us = 0;
  if (tb.budget_exceeded)
  {
    // Wait for a typing pause before retrying (Lua calls cub_ts_retry).
    tb.dirty = false;
    tb.retry_armed = true;
  }
  else
  {
    tb.dirty = true;
  }
}

fn void ts_on_delete(TextBuf* text, sz start, sz end)
{
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || start >= end) return;
  if (tb.grammar == null || tb.grammar.failed) return;

  ts_cancel_pending(tb);

  sz old_len = text.len();
  sz new_len = old_len > (end - start) ? old_len - (end - start) : 0;
  TsState* st = ts_state();
  if (ts_len_over_limit(st, new_len) || old_len > (sz)uint::max)
  {
    ts_drop_tree(tb);
    tb.too_large = true;
    tb.dirty = false;
    tb.work_us = 0;
    return;
  }
  tb.too_large = false;

  if (tb.tree != null)
  {
    LineCol slc = text.byte_to_line_col(start);
    LineCol elc = text.byte_to_line_col(end);
    TSPoint start_pt = { (uint)slc.line, (uint)slc.col };
    TSPoint old_end_pt = { (uint)elc.line, (uint)elc.col };
    TSInputEdit edit = {
      .start_byte = (uint)start,
      .old_end_byte = (uint)end,
      .new_end_byte = (uint)start,
      .start_point = start_pt,
      .old_end_point = old_end_pt,
      .new_end_point = start_pt,
    };
    ts_tree_edit(tb.tree, &edit);
    ts_injections_edit(tb, &edit);
  }

  tb.work_us = 0;
  if (tb.budget_exceeded)
  {
    tb.dirty = false;
    tb.retry_armed = true;
  }
  else
  {
    tb.dirty = true;
  }
}

fn void ts_on_reload(TextBuf* text)
{
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null) return;
  ts_cancel_pending(tb);
  ts_injections_clear(tb);
  if (tb.tree != null)
  {
    ts_tree_delete(tb.tree);
    tb.tree = null;
    tb.gen += 1;
  }
  tb.work_us = 0;
  tb.budget_exceeded = false;
  tb.retry_armed = false;
  tb.too_large = false;
  tb.dirty = (tb.grammar != null && !tb.grammar.failed);
}

fn void ts_buf_detach(TextBuf* text)
{
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null) return;
  ts_list_remove(tb);
  ts_cancel_pending(tb);
  ts_injections_clear(tb);
  tb.injections.free();
  if (tb.inj_parser != null) ts_parser_delete(tb.inj_parser);
  if (tb.tree != null)
  {
    ts_tree_delete(tb.tree);
    tb.tree = null;
  }
  if (tb.parser != null)
  {
    ts_parser_delete(tb.parser);
    tb.parser = null;
  }
  if (tb.pending_msg.len > 0) free(tb.pending_msg);
  free(tb);
  text.ts = null;
}

// ---------------------------------------------------------------------------
// Parsing (sliced, incremental, budget-guarded)
// ---------------------------------------------------------------------------

fn bool ts_buf_needs_parse(TsBuf* tb) @inline
{
  return tb != null && tb.grammar != null && !tb.grammar.failed && !tb.too_large && (tb.dirty || tb.parsing);
}

fn bool ts_buf_pending(TsBuf* tb) => ts_buf_needs_parse(tb) || ts_next_injection(tb) != null;

fn bool treesit_has_pending()
{
  TsState* st = ts_state();
  TsBuf* tb = st.active_head;
  while (tb != null)
  {
    if (ts_buf_pending(tb)) return true;
    tb = tb.next;
  }
  return false;
}

// Runs one parse slice on `tb` up to `slice_us` (0 = unlimited, still respects total budget).
// Returns true if a tree completed in this call.
fn bool ts_parse_slice_buf(TsBuf* tb, ulong slice_us)
{
  if (!ts_buf_needs_parse(tb)) return false;
  TsState* st = ts_state();
  TextBuf* text = tb.text;
  sz len = text.len();
  if (ts_len_over_limit(st, len))
  {
    ts_cancel_pending(tb);
    ts_drop_tree(tb);
    if (!tb.too_large)
    {
      tb.too_large = true;
      if (st.max_bytes > 0) { ts_set_msg(tb, "treesit: buffer exceeds treesit_max_bytes; syntax highlighting disabled"); }
    }
    tb.dirty = false;
    return false;
  }
  tb.too_large = false;

  if (tb.parser == null)
  {
    tb.parser = ts_parser_new();
    if (tb.parser == null || !ts_parser_set_language(tb.parser, tb.grammar.lang))
    {
      if (tb.parser != null) ts_parser_delete(tb.parser);
      tb.parser = null;
      tb.dirty = false;
      tb.parsing = false;
      return false;
    }
  }

  ulong elapsed;
  bool over;
  TSTree* new_tree = ts_run_slice(tb.parser, tb.tree, text, slice_us, tb.work_us, st.total_budget_us, &elapsed, &over);
  tb.last_slice_us = elapsed;
  if (elapsed > tb.max_slice_us) tb.max_slice_us = elapsed;
  tb.slice_count += 1;

  if (new_tree != null)
  {
    if (tb.tree != null) ts_tree_delete(tb.tree);
    tb.tree = new_tree;
    tb.gen += 1;
    tb.edits_at_gen = text.edits;
    tb.dirty = false;
    tb.parsing = false;
    tb.budget_exceeded = false;
    tb.budget_told = false;
    tb.retry_armed = false;
    tb.work_us = 0;
    tb.parse_count += 1;
    ui_state().redraw = true;
    return true;
  }

  if (over)
  {
    ts_parser_reset(tb.parser);
    tb.parsing = false;
    tb.dirty = false;
    tb.work_us = 0;
    tb.budget_drops += 1;
    tb.budget_exceeded = true;
    if (!tb.budget_told)
    {
      tb.budget_told = true;
      ts_set_msg(tb, "treesit: parse budget exceeded; keeping previous highlights");
    }
    return false;
  }

  // Paused at slice boundary; keep parser state for next slice.
  tb.parsing = true;
  tb.work_us += elapsed;
  return false;
}

fn bool ts_buf_shown(TsBuf* tb)
{
  UiState* u = ui_state();
  if (u.views_set)
  {
    for (int i = 0; i < u.order_len; i++)
    {
      UiView* v = &u.views[u.order[i]];
      if (v.used && v.state.buf == tb.buf_id) return true;
    }
    return false;
  }
  for (sz i = 0; i < MAX_VIEWS; i++)
  {
    if (u.views[i].used) return u.views[i].state.buf == tb.buf_id;
  }
  return false;
}

fn bool ts_step_pass(TsState* st, ulong slice, ulong start, bool shown)
{
  int count = 0;
  for (TsBuf* b = st.active_head; b != null; b = b.next) count++;
  if (count == 0) return false;
  TsBuf* scan = st.step_cursor != null ? st.step_cursor : st.active_head;
  for (int i = 0; i < count; i++)
  {
    TsBuf* next = scan.next != null ? scan.next : st.active_head;
    if (ts_buf_shown(scan) == shown && ts_buf_pending(scan))
    {
      ulong elapsed = ts_now_us() - start;
      if (elapsed >= slice) return true;
      st.step_cursor = next;
      if (ts_buf_needs_parse(scan))
      {
        (void)ts_parse_slice_buf(scan, slice - elapsed);
      }
      else
      {
        while (TsInjection* inj = ts_next_injection(scan))
        {
          ts_parse_slice_injection(scan, inj, slice - elapsed);
          elapsed = ts_now_us() - start;
          if (elapsed >= slice) return true;
        }
      }
      if (ts_now_us() - start >= slice) return true;
    }
    scan = next;
  }
  return false;
}

// Steps pending parses up to `budget_us` total across buffers. Buffers shown in a
// view go first; buffers take turns so one cannot consume another's whole budget.
// Returns true if any buffer still has pending work.
fn bool treesit_step(ulong budget_us)
{
  TsState* st = ts_state();
  ulong slice = budget_us > 0 ? budget_us : st.slice_us;
  ulong start = ts_now_us();
  if (ts_step_pass(st, slice, start, true)) return treesit_has_pending();
  (void)ts_step_pass(st, slice, start, false);
  return treesit_has_pending();
}

// ---------------------------------------------------------------------------
// Predicate evaluation (#eq?, #any-of?, #lua-match? and not- forms)
// ---------------------------------------------------------------------------

fn bool ts_class_esc(char e, char c)
{
  switch (e)
  {
    case 'a': return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    case 'c': return c < 0x20 || c == 0x7f;
    case 'd': return c >= '0' && c <= '9';
    case 'g': return c > 0x20 && c < 0x7f;
    case 'l': return c >= 'a' && c <= 'z';
    case 'p': return c > 0x20 && c < 0x7f && !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'));
    case 's': return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f';
    case 'u': return c >= 'A' && c <= 'Z';
    case 'w': return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    case 'x': return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
    case 'z': return c == 0;
    case 'A': return !ts_class_esc('a', c);
    case 'C': return !ts_class_esc('c', c);
    case 'D': return !ts_class_esc('d', c);
    case 'G': return !ts_class_esc('g', c);
    case 'L': return !ts_class_esc('l', c);
    case 'P': return !ts_class_esc('p', c);
    case 'S': return !ts_class_esc('s', c);
    case 'U': return !ts_class_esc('u', c);
    case 'W': return !ts_class_esc('w', c);
    case 'X': return !ts_class_esc('x', c);
    case 'Z': return c != 0;
    default:  return c == e;
  }
}

fn sz ts_class_end(String pat, sz p)
{
  p += 1;
  if (p < pat.len && pat[p] == '^') p += 1;
  if (p < pat.len && pat[p] == ']') p += 1;
  while (p < pat.len && pat[p] != ']')
  {
    if (pat[p] == '%' && p + 1 < pat.len) { p += 2; } else { p += 1; }
  }
  return p < pat.len ? p + 1 : pat.len;
}

fn sz ts_item_end(String pat, sz p)
{
  if (pat[p] == '%') return p + 1 < pat.len ? p + 2 : p + 1;
  if (pat[p] == '[') return ts_class_end(pat, p);
  return p + 1;
}

fn bool ts_class_accepts(char c, String pat, sz p, sz q)
{
  p += 1;
  bool neg = false;
  if (p < q && pat[p] == '^') { neg = true; p += 1; }
  bool hit = false;
  while (p < q - 1)
  {
    if (pat[p] == '%' && p + 1 < q - 1)
    {
      if (ts_class_esc(pat[p + 1], c)) hit = true;
      p += 2;
    }
    else if (p + 2 < q - 1 && pat[p + 1] == '-')
    {
      if (c >= pat[p] && c <= pat[p + 2]) hit = true;
      p += 3;
    }
    else
    {
      if (c == pat[p]) hit = true;
      p += 1;
    }
  }
  return neg ? !hit : hit;
}

fn bool ts_item_accepts(char c, String pat, sz p)
{
  if (pat[p] == '.') return true;
  if (pat[p] == '%') return p + 1 < pat.len && ts_class_esc(pat[p + 1], c);
  if (pat[p] == '[') return ts_class_accepts(c, pat, p, ts_class_end(pat, p));
  return c == pat[p];
}

fn bool ts_lua_match_at(String text, sz ti, String pat, sz pi, int depth)
{
  if (depth > 32) return false;
  while (pi < pat.len)
  {
    if (pat[pi] == '$' && pi + 1 == pat.len) return ti == text.len;
    sz ep = ts_item_end(pat, pi);
    bool match = ti < text.len && ts_item_accepts(text[ti], pat, pi);
    if (ep < pat.len)
    {
      char q = pat[ep];
      if (q == '?')
      {
        if (match && ts_lua_match_at(text, ti + 1, pat, ep + 1, depth + 1)) return true;
        pi = ep + 1;
        continue;
      }
      if (q == '*' || q == '+')
      {
        if (q == '+' && !match) return false;
        sz start = q == '+' ? ti + 1 : ti;
        sz k = start;
        while (k < text.len && ts_item_accepts(text[k], pat, pi)) k += 1;
        while (true)
        {
          if (ts_lua_match_at(text, k, pat, ep + 1, depth + 1)) return true;
          if (k == start) break;
          k -= 1;
        }
        return false;
      }
      if (q == '-')
      {
        sz k = ti;
        while (true)
        {
          if (ts_lua_match_at(text, k, pat, ep + 1, depth + 1)) return true;
          if (k >= text.len || !ts_item_accepts(text[k], pat, pi)) break;
          k += 1;
        }
        return false;
      }
    }
    if (!match) return false;
    ti += 1;
    pi = ep;
  }
  return true;
}

fn bool ts_lua_match(String text, String pat)
{
  if (text.len > TS_LUA_MATCH_MAX_TEXT) return false;
  if (pat.len > 0 && pat[0] == '^') return ts_lua_match_at(text, 0, pat, 1, 0);
  for (sz i = 0; i <= text.len; i++)
  {
    if (ts_lua_match_at(text, i, pat, 0, 0)) return true;
  }
  return false;
}

fn bool ts_read_node_text(TextBuf* text, TSNode node, char[] buf, String* out)
{
  uint s = ts_node_start_byte(node);
  uint e = ts_node_end_byte(node);
  if (e < s || (sz)e > text.len()) return false;
  sz n = (sz)(e - s);
  if (n > buf.len) return false;
  if (n > 0) (void)text.read((sz)s, buf[:n]);
  *out = (String)buf[:n];
  return true;
}

fn bool ts_pred_arg_text(TSQuery* q, TSQueryMatch* match, TextBuf* text, TSQueryPredicateStep arg, char[] buf, String* out)
{
  if (arg.type == TS_QUERY_PREDICATE_STEP_TYPE_STRING)
  {
    uint len = 0;
    char* ptr = ts_query_string_value_for_id(q, arg.value_id, &len);
    *out = (String)ptr[:len];
    return true;
  }
  if (arg.type == TS_QUERY_PREDICATE_STEP_TYPE_CAPTURE)
  {
    for (ushort i = 0; i < match.capture_count; i++)
    {
      if (match.captures[i].index == arg.value_id)
      {
        return ts_read_node_text(text, match.captures[i].node, buf, out);
      }
    }
  }
  return false;
}

// Evaluates all predicates of a match. Damaged known predicates fail closed (return false).
fn bool ts_predicates_pass(TSQuery* q, uint pattern, TSQueryMatch* match, TextBuf* text)
{
  uint steps = 0;
  TSQueryPredicateStep* step = ts_query_predicates_for_pattern(q, pattern, &steps);
  if (steps == 0) return true;

  char[TS_LUA_MATCH_MAX_TEXT] buf_a;
  char[TS_LUA_MATCH_MAX_TEXT] buf_b;
  uint i = 0;
  while (i < steps)
  {
    if (step[i].type == TS_QUERY_PREDICATE_STEP_TYPE_DONE)
    {
      i += 1;
      continue;
    }
    uint end = i;
    while (end < steps && step[end].type != TS_QUERY_PREDICATE_STEP_TYPE_DONE) end += 1;
    uint count = end - i;
    if (step[i].type != TS_QUERY_PREDICATE_STEP_TYPE_STRING) return false;
    uint nlen = 0;
    char* nptr = ts_query_string_value_for_id(q, step[i].value_id, &nlen);
    String name = (String)nptr[:nlen];

    if (name == "eq?" || name == "not-eq?")
    {
      if (count != 3) return false;
      String a, b;
      if (!ts_pred_arg_text(q, match, text, step[i + 1], buf_a[..], &a)
        || !ts_pred_arg_text(q, match, text, step[i + 2], buf_b[..], &b))
      {
        return false;
      }
      bool eq = a == b;
      if (name == "eq?" && !eq) return false;
      if (name == "not-eq?" && eq) return false;
    }
    else if (name == "any-of?" || name == "not-any-of?")
    {
      if (count < 3) return false;
      String val;
      if (!ts_pred_arg_text(q, match, text, step[i + 1], buf_a[..], &val)) return false;
      bool hit = false;
      for (uint k = 2; k < count; k++)
      {
        String opt;
        if (!ts_pred_arg_text(q, match, text, step[i + k], buf_b[..], &opt)) return false;
        if (val == opt) { hit = true; break; }
      }
      if (name == "any-of?" && !hit) return false;
      if (name == "not-any-of?" && hit) return false;
    }
    else if (name == "lua-match?" || name == "not-lua-match?")
    {
      if (count != 3) return false;
      String val, pat;
      if (!ts_pred_arg_text(q, match, text, step[i + 1], buf_a[..], &val)
        || !ts_pred_arg_text(q, match, text, step[i + 2], buf_b[..], &pat))
      {
        return false;
      }
      bool matched = ts_lua_match(val, pat);
      if (name == "lua-match?" && !matched) return false;
      if (name == "not-lua-match?" && matched) return false;
    }
    // Unknown predicates (including #set!) are ignored for highlight matching.
    i = end + 1;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Visible-range syntax highlighting (cached per view)
// ---------------------------------------------------------------------------

struct TsByteRange
{
  sz start;
  sz end;
}

struct SyntaxCacheKey
{
  bool valid;
  long buf;
  ulong ts_gen;
  ulong text_edits;
  uint face_gen;
  ulong span_gen;
  ulong folds_gen;
  ulong narrow_gen;
  int wrap;
  int scroll_x;
  ulong inj_gen;
  uint range_count;
  ulong range_hash;
}

fn ulong ts_ranges_hash(TsByteRange[] ranges)
{
  ulong h = 1469598103934665603UL;
  h = (h ^ (ulong)ranges.len) * 1099511628211UL;
  foreach (r : ranges)
  {
    h = (h ^ (ulong)r.start) * 1099511628211UL;
    h = (h ^ (ulong)r.end) * 1099511628211UL;
  }
  return h;
}

fn int cub_span_less(CubSpan a, CubSpan b) @inline
{
  if (a.start != b.start) return a.start < b.start ? -1 : 1;
  if (a.priority != b.priority) return a.priority < b.priority ? -1 : 1;
  return 0;
}

fn void cub_span_sift_down(CubSpan[] arr, sz root, sz end)
{
  while (true)
  {
    sz child = root * 2 + 1;
    if (child >= end) return;
    if (child + 1 < end && cub_span_less(arr[child], arr[child + 1]) < 0) child += 1;
    if (cub_span_less(arr[root], arr[child]) >= 0) return;
    CubSpan swap = arr[root];
    arr[root] = arr[child];
    arr[child] = swap;
    root = child;
  }
}

fn void cub_span_heapsort(CubSpan[] arr)
{
  if (arr.len < 2) return;
  for (sz i = arr.len / 2; i > 0; i--) cub_span_sift_down(arr, i - 1, arr.len);
  for (sz end = arr.len; end > 1; end--)
  {
    CubSpan swap = arr[0];
    arr[0] = arr[end - 1];
    arr[end - 1] = swap;
    cub_span_sift_down(arr, 0, end - 1);
  }
}

// Drops lowest-(priority, index) active spans when more than MAX_SPAN_OVERLAP
// cover one byte so SpanSet.set never rejects the push.
fn void ts_cap_overlap(List{CubSpan}* spans)
{
  sz n = spans.len();
  if (n <= (sz)MAX_SPAN_OVERLAP) return;
  CubSpan[] arr = spans.array_view();
  cub_span_heapsort(arr);

  sz[MAX_SPAN_OVERLAP] act_idx;
  long[MAX_SPAN_OVERLAP] act_end;
  int[MAX_SPAN_OVERLAP] act_pri;
  int live = 0;
  for (sz i = 0; i < n; i++)
  {
    long start = arr[i].start;
    int w = 0;
    for (int j = 0; j < live; j++)
    {
      if (act_end[j] > start)
      {
        act_idx[w] = act_idx[j];
        act_end[w] = act_end[j];
        act_pri[w] = act_pri[j];
        w += 1;
      }
    }
    live = w;
    if (live == MAX_SPAN_OVERLAP)
    {
      int low = 0;
      for (int j = 1; j < live; j++)
      {
        if (act_pri[j] < act_pri[low] || (act_pri[j] == act_pri[low] && act_idx[j] < act_idx[low]))
        {
          low = j;
        }
      }
      arr[act_idx[low]].face = 0;
      act_idx[low] = i;
      act_end[low] = arr[i].end;
      act_pri[low] = arr[i].priority;
    }
    else
    {
      act_idx[live] = i;
      act_end[live] = arr[i].end;
      act_pri[live] = arr[i].priority;
      live += 1;
    }
  }
}

fn void ts_collect_spans_for_query(TextBuf* text, TsGrammar* g, TSTree* tree,
                                    sz start_byte, sz end_byte, int pri_base,
                                    List{CubSpan}* out, List{CubSpan}* layout_out = null)
{
  if (g == null || g.hl_query == null || tree == null || end_byte <= start_byte) return;
  TsState* qst = ts_state();
  qst.query_bytes += (ulong)(end_byte - start_byte);
  qst.query_ranges += 1;
  TSQueryCursor* cursor = ts_query_cursor_new();
  if (cursor == null) return;
  defer ts_query_cursor_delete(cursor);

  ts_query_cursor_set_match_limit(cursor, TS_QUERY_MATCH_LIMIT);
  (void)ts_query_cursor_set_byte_range(cursor, (uint)start_byte, (uint)end_byte);
  ts_query_cursor_exec(cursor, g.hl_query, ts_tree_root_node(tree));

  TSQueryMatch match;
  while (ts_query_cursor_next_match(cursor, &match))
  {
    if (!ts_predicates_pass(g.hl_query, (uint)match.pattern_index, &match, text)) continue;
    for (ushort i = 0; i < match.capture_count; i++)
    {
      TSQueryCapture cap = match.captures[i];
      if ((sz)cap.index >= g.capture_faces.len) continue;
      int face = g.capture_faces[cap.index];
      if (face <= 0) continue;
      uint ns = ts_node_start_byte(cap.node);
      uint ne = ts_node_end_byte(cap.node);
      sz cs = (sz)ns < start_byte ? start_byte : (sz)ns;
      sz ce = (sz)ne > end_byte ? end_byte : (sz)ne;
      if (ce <= cs) continue;
      CubSpan sp = {
        .start = (long)cs,
        .end = (long)ce,
        .face = face,
        .priority = pri_base + (int)match.pattern_index,
      };
      out.push(sp);
      if (layout_out != null && g.capture_is_layout[cap.index])
      {
        layout_out.push(sp);
      }
    }
  }
}

fn String ts_normalize_inj_lang(String raw)
{
  while (raw.len > 0 && (raw[0] == ' ' || raw[0] == '\t' || raw[0] == '\r' || raw[0] == '\n')) raw = raw[1..];
  while (raw.len > 0 && (raw[raw.len - 1] == ' ' || raw[raw.len - 1] == '\t' || raw[raw.len - 1] == '\r' || raw[raw.len - 1] == '\n')) raw = raw[:raw.len - 1];
  return ts_canonical_lang(raw);
}

fn String ts_query_set_directive(TSQuery* q, uint pattern, String key)
{
  uint steps = 0;
  TSQueryPredicateStep* step = ts_query_predicates_for_pattern(q, pattern, &steps);
  uint i = 0;
  while (i < steps)
  {
    if (step[i].type == TS_QUERY_PREDICATE_STEP_TYPE_DONE) { i += 1; continue; }
    uint end = i;
    while (end < steps && step[end].type != TS_QUERY_PREDICATE_STEP_TYPE_DONE) end += 1;
    uint count = end - i;
    if (count == 3
      && step[i].type == TS_QUERY_PREDICATE_STEP_TYPE_STRING
      && step[i + 1].type == TS_QUERY_PREDICATE_STEP_TYPE_STRING
      && step[i + 2].type == TS_QUERY_PREDICATE_STEP_TYPE_STRING)
    {
      uint l0;
      uint l1;
      uint l2;
      String p0 = (String)ts_query_string_value_for_id(q, step[i].value_id, &l0)[:l0];
      String p1 = (String)ts_query_string_value_for_id(q, step[i + 1].value_id, &l1)[:l1];
      String p2 = (String)ts_query_string_value_for_id(q, step[i + 2].value_id, &l2)[:l2];
      if (p0 == "set!" && p1 == key) return p2;
    }
    i = end + 1;
  }
  return "";
}

// Content ranges of an injection node, leaving out block_continuation markers
// (`> ` and list indents) so quoted and list code parses cleanly.
fn void ts_content_ranges(TSNode content, List{TsByteRange}* out)
{
  sz rs = ts_node_start_byte(content);
  sz re = ts_node_end_byte(content);
  if (re <= rs) return;
  sz from = rs;
  TSTreeCursor cursor = ts_tree_cursor_new(content);
  defer ts_tree_cursor_delete(&cursor);
  bool more = ts_tree_cursor_goto_first_child(&cursor);
  while (more)
  {
    TSNode child = ts_tree_cursor_current_node(&cursor);
    sz cs = ts_node_start_byte(child);
    sz ce = ts_node_end_byte(child);
    // In a plain fence they are there for every line, but empty.
    if (ce > cs && ts_node_type_string(child) == "block_continuation")
    {
      if (cs > from) out.push({ .start = from, .end = cs });
      from = ce;
    }
    more = ts_tree_cursor_goto_next_sibling(&cursor);
  }
  if (re > from) out.push({ .start = from, .end = re });
}

fn TSRange ts_make_range(TextBuf* text, TsByteRange r)
{
  LineCol slc = text.byte_to_line_col(r.start);
  LineCol elc = text.byte_to_line_col(r.end);
  return {
    .start_point = { .row = (uint)slc.line, .column = (uint)slc.col },
    .end_point = { .row = (uint)elc.line, .column = (uint)elc.col },
    .start_byte = (uint)r.start,
    .end_byte = (uint)r.end,
  };
}

// Colours of the injections in a visible range (one level: markdown_inline, fenced code). Those
// without a tree yet are left to treesit_step.
fn void ts_collect_injections(TsBuf* tb, sz start_byte, sz end_byte,
                              List{CubSpan}* out, List{CubSpan}* layout_out)
{
  if (end_byte <= start_byte) return;
  TextBuf* text = tb.text;
  TSQuery* iq = tb.grammar.inj_query;

  TSQueryCursor* cursor = ts_query_cursor_new();
  if (cursor == null) return;
  defer ts_query_cursor_delete(cursor);

  ts_query_cursor_set_match_limit(cursor, TS_QUERY_MATCH_LIMIT);
  (void)ts_query_cursor_set_byte_range(cursor, (uint)start_byte, (uint)end_byte);
  ts_query_cursor_exec(cursor, iq, ts_tree_root_node(tb.tree));

  char[64] lang_buf;
  TSQueryMatch match;
  while (ts_query_cursor_next_match(cursor, &match))
  {
    if (!ts_predicates_pass(iq, (uint)match.pattern_index, &match, text)) continue;
    bool has_content = false;
    TSNode content_node;
    bool has_lang = false;
    TSNode lang_node;

    for (ushort i = 0; i < match.capture_count; i++)
    {
      TSQueryCapture cap = match.captures[i];
      uint clen = 0;
      String cname = (String)ts_query_capture_name_for_id(iq, cap.index, &clen)[:clen];
      if (cname == "injection.content")
      {
        content_node = cap.node;
        has_content = true;
      }
      else if (cname == "injection.language")
      {
        lang_node = cap.node;
        has_lang = true;
      }
    }
    if (!has_content) continue;

    String lang_name = "";
    if (has_lang)
    {
      if (!ts_read_node_text(text, lang_node, lang_buf[..], &lang_name)) continue;
    }
    else
    {
      lang_name = ts_query_set_directive(iq, (uint)match.pattern_index, "injection.language");
    }
    lang_name = ts_normalize_inj_lang(lang_name);
    if (lang_name.len == 0 || lang_name == tb.grammar.name) continue;

    TsGrammar* inj_g = ts_load_grammar_for_fence(lang_name);
    if (inj_g == null || inj_g.failed || inj_g.hl_query == null) continue;

    uint rs = ts_node_start_byte(content_node);
    uint re = ts_node_end_byte(content_node);
    if (re <= rs) continue;

    List{TsByteRange} content_ranges;
    content_ranges.init(mem);
    defer content_ranges.free();
    ts_content_ranges(content_node, &content_ranges);
    if (content_ranges.len() == 0) continue;
    TsInjection* inj = ts_injection_for(tb, inj_g, content_ranges.array_view());
    if (inj == null || inj.tree == null) continue;

    sz cs = (sz)rs < start_byte ? start_byte : (sz)rs;
    sz ce = (sz)re > end_byte ? end_byte : (sz)re;
    if (ce > cs)
    {
      ts_collect_spans_for_query(text, inj_g, inj.tree, cs, ce, 10000, out,
        inj_g.has_layout_captures ? layout_out : null);
    }
  }
}

fn void ts_update_view_syntax(UiView* v, TextBuf* text, List{TsByteRange}* ranges)
{
  TsBuf* tb = text != null ? (TsBuf*)text.ts : null;
  if (tb == null || tb.tree == null || tb.grammar == null || tb.grammar.failed)
  {
    if (!v.syntax_spans.is_empty()) v.syntax_spans.free();
    if (!v.syntax_layout_spans.is_empty()) v.syntax_layout_spans.free();
    v.syntax_key = {};
    return;
  }

  TsState* st = ts_state();
  SyntaxCacheKey key = {
    .valid = true,
    .buf = v.state.buf,
    .ts_gen = tb.gen,
    .text_edits = text.edits,
    .face_gen = st.face_gen,
    .span_gen = st.span_gen,
    .folds_gen = v.folds_gen,
    .narrow_gen = v.narrow_gen,
    .wrap = v.state.wrap,
    .scroll_x = v.state.scroll_x,
    .inj_gen = tb.inj_gen,
    .range_count = (uint)ranges.len(),
    .range_hash = ts_ranges_hash(ranges.array_view()),
  };
  if (v.syntax_key.valid
    && v.syntax_key.buf == key.buf
    && v.syntax_key.ts_gen == key.ts_gen
    && v.syntax_key.text_edits == key.text_edits
    && v.syntax_key.face_gen == key.face_gen
    && v.syntax_key.span_gen == key.span_gen
    && v.syntax_key.folds_gen == key.folds_gen
    && v.syntax_key.narrow_gen == key.narrow_gen
    && v.syntax_key.wrap == key.wrap
    && v.syntax_key.scroll_x == key.scroll_x
    && v.syntax_key.inj_gen == key.inj_gen
    && v.syntax_key.range_count == key.range_count
    && v.syntax_key.range_hash == key.range_hash)
  {
    return;
  }

  List{CubSpan} spans;
  spans.init(mem);
  defer spans.free();
  List{CubSpan} lay_spans;
  lay_spans.init(mem);
  defer lay_spans.free();

  foreach (r : ranges.array_view())
  {
    ts_collect_spans_for_query(text, tb.grammar, tb.tree, r.start, r.end, 0, &spans,
      tb.grammar.has_layout_captures ? &lay_spans : null);
  }
  if (tb.grammar.inj_query != null)
  {
    tb.inj_pass += 1;
    foreach (r : ranges.array_view()) ts_collect_injections(tb, r.start, r.end, &spans, &lay_spans);
  }
  ts_cap_overlap(&spans);
  ts_cap_overlap(&lay_spans);

  if (spans.len() > 0)
  {
    CubSpan[] arr = spans.array_view();
    (void)v.syntax_spans.set(arr.ptr, (int)arr.len);
  }
  else
  {
    v.syntax_spans.free();
  }
  if (lay_spans.len() > 0)
  {
    CubSpan[] larr = lay_spans.array_view();
    (void)v.syntax_layout_spans.set(larr.ptr, (int)larr.len);
  }
  else
  {
    v.syntax_layout_spans.free();
  }
  v.syntax_key = key;
}

// ---------------------------------------------------------------------------
// C ABI exports (called from Lua via core.lua)
// ---------------------------------------------------------------------------

fn int cub_ts_attach(long buf, char* lang_ptr, long lang_len) @export("cub_ts_attach")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  if (lang_ptr == null || lang_len <= 0) return CUB_E_INVALID;
  String lang = (String)api_bytes(lang_ptr, lang_len);

  TsState* st = ts_state();
  st.span_gen += 1;
  TsGrammar* g = ts_load_grammar(lang, true);
  if (g == null || g.failed)
  {
    if (text.ts != null) ts_buf_detach(text);
    return CUB_E_NOT_FOUND;
  }

  TsBuf* tb = (TsBuf*)text.ts;
  if (tb != null)
  {
    if (tb.grammar == g) return CUB_OK;
    ts_buf_detach(text);
  }

  tb = mem::new(TsBuf);
  tb.text = text;
  tb.buf_id = buf;
  tb.grammar = g;
  tb.dirty = true;
  tb.injections.init(mem);
  text.ts = tb;
  ts_list_add(tb);

  if (ts_len_over_limit(st, text.len()))
  {
    tb.too_large = true;
    tb.dirty = false;
    if (st.max_bytes > 0) { ts_set_msg(tb, "treesit: buffer exceeds treesit_max_bytes; syntax highlighting disabled"); }
  }
  return CUB_OK;
}

fn int cub_ts_detach(long buf) @export("cub_ts_detach")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  ts_state().span_gen += 1;
  if (text.ts != null) ts_buf_detach(text);
  return CUB_OK;
}

fn int cub_ts_set_extra_path(char* path_ptr, long path_len) @export("cub_ts_set_extra_path")
{
  TsState* st = ts_state();
  if (path_len < 0) return CUB_E_INVALID;
  if (st.extra_path.len > 0) free(st.extra_path);
  st.extra_path = (path_ptr != null && path_len > 0) ? ((String)api_bytes(path_ptr, path_len)).copy(mem) : "";
  st.warned_relative = false;
  return CUB_OK;
}

fn void cub_ts_set_max_bytes(long max_bytes) @export("cub_ts_set_max_bytes")
{
  TsState* st = ts_state();
  st.max_bytes = max_bytes > 0 ? (sz)max_bytes : 0;
  TsBuf* tb = st.active_head;
  while (tb != null)
  {
    TsBuf* next = tb.next;
    ts_apply_limit(tb);
    tb = next;
  }
}

fn void cub_ts_set_budget_us(long slice_us, long total_us) @export("cub_ts_set_budget_us")
{
  TsState* st = ts_state();
  if (slice_us > 0) st.slice_us = (ulong)slice_us;
  if (total_us > 0) st.total_budget_us = (ulong)total_us;
}

fn int cub_ts_set_face_id(char* name_ptr, long name_len, int face_id) @export("cub_ts_set_face_id")
{
  if (name_ptr == null || name_len <= 0 || face_id < 0 || face_id >= MAX_FACES) return CUB_E_INVALID;
  TsState* st = ts_state();
  String name = (String)api_bytes(name_ptr, name_len);
  foreach (i, n : TS_CAP_NAMES)
  {
    if (n == name)
    {
      st.face_ids[i] = face_id;
      st.faces_ready = true;
      st.face_gen += 1;
      ts_update_all_grammar_faces();
      ui_state().redraw = true;
      return CUB_OK;
    }
  }
  return CUB_E_INVALID;
}

fn int cub_ts_has_pending() @export("cub_ts_has_pending")
{
  return treesit_has_pending() ? 1 : 0;
}

fn int cub_ts_step(long budget_us) @export("cub_ts_step")
{
  ulong b = budget_us > 0 ? (ulong)budget_us : ts_state().slice_us;
  return treesit_step(b) ? 1 : 0;
}

fn int cub_ts_parse_now(long buf) @export("cub_ts_parse_now")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.grammar == null || tb.grammar.failed) return CUB_E_NOT_FOUND;
  if (tb.budget_exceeded)
  {
    tb.budget_exceeded = false;
    tb.retry_armed = false;
    tb.dirty = true;
  }
  while (ts_buf_needs_parse(tb))
  {
    if (ts_parse_slice_buf(tb, ts_state().total_budget_us)) break;
    if (tb.budget_exceeded || tb.too_large) return CUB_E_INVALID;
  }
  while (TsInjection* inj = ts_next_injection(tb)) ts_parse_slice_injection(tb, inj, 0);
  return CUB_OK;
}

fn int cub_ts_retry(long buf) @export("cub_ts_retry")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null) return CUB_OK;
  if (tb.budget_exceeded && tb.retry_armed)
  {
    tb.budget_exceeded = false;
    tb.retry_armed = false;
    tb.work_us = 0;
    tb.dirty = true;
  }
  if (tb.inj_retry)
  {
    tb.inj_retry = false;
    foreach (inj : tb.injections.array_view()) if (inj.dirty) inj.given_up = false;
  }
  return CUB_OK;
}

fn int cub_ts_needs_retry(long buf) @export("cub_ts_needs_retry")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  TsBuf* tb = (TsBuf*)text.ts;
  return (tb != null && (tb.retry_armed || tb.inj_retry)) ? 1 : 0;
}

// Copies and clears the pending one-shot message (for `buf`, or global if buf == 0).
fn long cub_ts_take_message(long buf, char* out, long cap) @export("cub_ts_take_message")
{
  if (cap < 0) return CUB_E_INVALID;
  String msg = "";
  bool found = false;
  if (buf > 0)
  {
    TextBuf* text = api_buf(buf);
    if (text == null) return CUB_E_BAD_HANDLE;
    TsBuf* tb = (TsBuf*)text.ts;
    if (tb != null && tb.has_msg)
    {
      msg = tb.pending_msg;
      found = true;
    }
  }
  else
  {
    TsState* st = ts_state();
    if (st.has_last_msg)
    {
      msg = st.last_msg;
      found = true;
    }
  }
  if (!found) return 0;
  long len = (long)msg.len;
  if (len <= cap && out != null)
  {
    if (len > 0) mem::copy(out, msg.ptr, (sz)len);
    if (buf > 0)
    {
      TsBuf* tb = (TsBuf*)api_buf(buf).ts;
      tb.has_msg = false;
      if (tb.pending_msg.len > 0) free(tb.pending_msg);
      tb.pending_msg = "";
    }
    else
    {
      TsState* st = ts_state();
      st.has_last_msg = false;
      if (st.last_msg.len > 0) free(st.last_msg);
      st.last_msg = "";
    }
  }
  return len;
}

// Returns the S-expression of the root node (for testing equality with a fresh parse).
fn long cub_ts_sexp(long buf, char* out, long cap) @export("cub_ts_sexp")
{
  if (cap < 0) return CUB_E_INVALID;
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null) return 0;
  char* s = ts_node_string(ts_tree_root_node(tb.tree));
  if (s == null) return 0;
  defer libc::free(s);
  long len = (long)libc::strlen((ZString)s);
  if (len <= cap && out != null && len > 0)
  {
    mem::copy(out, s, (sz)len);
  }
  return len;
}

fn bool ts_nodes_equal(TSNode a, TSNode b)
{
  bool an = ts_node_is_null(a);
  bool bn = ts_node_is_null(b);
  if (an || bn) return an && bn;
  if (ts_node_start_byte(a) != ts_node_start_byte(b)
    || ts_node_end_byte(a) != ts_node_end_byte(b)) return false;
  TSPoint sa = ts_node_start_point(a);
  TSPoint sb = ts_node_start_point(b);
  TSPoint ea = ts_node_end_point(a);
  TSPoint eb = ts_node_end_point(b);
  if (sa.row != sb.row || sa.column != sb.column || ea.row != eb.row || ea.column != eb.column)
  {
    return false;
  }
  char* ta = ts_node_type(a);
  char* tb = ts_node_type(b);
  if (ta == null || tb == null)
  {
    if (ta != tb) return false;
  }
  else if (libc::strcmp((ZString)ta, (ZString)tb) != 0)
  {
    return false;
  }
  if (ts_node_is_named(a) != ts_node_is_named(b)) return false;
  uint ca = ts_node_child_count(a);
  if (ca != ts_node_child_count(b)) return false;
  for (uint i = 0; i < ca; i++)
  {
    if (!ts_nodes_equal(ts_node_child(a, i), ts_node_child(b, i))) return false;
  }
  return true;
}

fn bool ts_node_points_ok(TSNode node, TextBuf* text)
{
  if (ts_node_is_null(node)) return true;
  uint sb = ts_node_start_byte(node);
  uint eb = ts_node_end_byte(node);
  if (sb > eb || (sz)eb > text.len()) return false;
  LineCol slc = text.byte_to_line_col((sz)sb);
  LineCol elc = text.byte_to_line_col((sz)eb);
  TSPoint sp = ts_node_start_point(node);
  TSPoint ep = ts_node_end_point(node);
  if ((sz)sp.row != slc.line || (sz)sp.column != slc.col) return false;
  if ((sz)ep.row != elc.line || (sz)ep.column != elc.col) return false;
  uint c = ts_node_child_count(node);
  for (uint i = 0; i < c; i++)
  {
    if (!ts_node_points_ok(ts_node_child(node, i), text)) return false;
  }
  return true;
}

// Checks every node's byte range and point against the current text, without reparsing.
fn int cub_ts_verify_points(long buf) @export("cub_ts_verify_points")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null) return CUB_E_NOT_FOUND;
  return ts_node_points_ok(ts_tree_root_node(tb.tree), text) ? 1 : 0;
}

// Compares the buffer's incremental tree against a fresh parse of the current text,
// including every node's type, byte range and points.
// Returns 1 if equal, 0 if different, negative on error.
fn int cub_ts_verify_fresh(long buf) @export("cub_ts_verify_fresh")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null || tb.grammar == null || tb.grammar.failed) return CUB_E_NOT_FOUND;

  TSParser* p = ts_parser_new();
  if (p == null) return CUB_E_INVALID;
  defer ts_parser_delete(p);
  if (!ts_parser_set_language(p, tb.grammar.lang)) return CUB_E_INVALID;

  TsRopeInput ri = { .text = text };
  TSInput input = ts_make_rope_input(&ri);
  TSTree* fresh = ts_parser_parse(p, null, input);
  if (fresh == null) return 0;
  defer ts_tree_delete(fresh);

  return ts_nodes_equal(ts_tree_root_node(tb.tree), ts_tree_root_node(fresh)) ? 1 : 0;
}

// Copies the grammar failure reason ("missing", "abi", "symbol") for `lang`.
fn long cub_ts_grammar_status(char* lang_ptr, long lang_len, char* out, long cap) @export("cub_ts_grammar_status")
{
  if (lang_ptr == null || lang_len <= 0 || cap < 0) return CUB_E_INVALID;
  String lang = (String)api_bytes(lang_ptr, lang_len);
  TsGrammar* g = ts_load_grammar(lang, false);
  String status = (g == null) ? "missing" : (g.failed ? g.fail_reason : "ok");
  long len = (long)status.len;
  if (len <= cap && out != null && len > 0) mem::copy(out, status.ptr, (sz)len);
  return len;
}

// Copies and returns node hierarchy at `pos` for `treesit_inspect`.
fn long cub_ts_node_info(long buf, long pos, char* out, long cap) @export("cub_ts_node_info")
{
  if (cap < 0) return CUB_E_INVALID;
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)text.len()) return CUB_E_RANGE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null) return 0;

  DString ds;
  ds.init(mem);
  defer ds.free();

  TSNode root = ts_tree_root_node(tb.tree);
  TSNode cur = ts_node_named_descendant_for_byte_range(root, (uint)pos, (uint)pos);
  int depth = 0;
  while (!ts_node_is_null(cur) && depth < 64)
  {
    uint sb = ts_node_start_byte(cur);
    uint eb = ts_node_end_byte(cur);
    TSPoint sp = ts_node_start_point(cur);
    TSPoint ep = ts_node_end_point(cur);
    char* tptr = ts_node_type(cur);
    String tname = tptr != null ? ((ZString)tptr).str_view() : "?";
    ds.appendf("%s%s [%d..%d] (%d:%d..%d:%d)%s\n",
      depth == 0 ? "node: " : "  <- ",
      tname, sb, eb,
      sp.row + 1, sp.column + 1, ep.row + 1, ep.column + 1,
      ts_node_has_error(cur) ? " [ERROR]" : "");
    cur = ts_node_parent(cur);
    depth += 1;
  }
  String s = ds.str_view();
  long len = (long)s.len;
  if (len <= cap && out != null && len > 0) mem::copy(out, s.ptr, (sz)len);
  return len;
}

fn bool ts_type_is_text(String t)
{
  return t.contains("comment") || t.contains("string") || t.contains("char_literal")
      || t.contains("scalar");
}

fn bool ts_type_is_block(String t)
{
  return t == "block" || t == "compound_stmt" || t == "compound_statement"
      || t == "statement_block";
}

fn bool ts_bracket_at(TextBuf* text, uint pos)
{
  if ((sz)pos >= text.len()) return false;
  char[1] b;
  (void)text.read((sz)pos, b[..]);
  return b[0] == '(' || b[0] == '[' || b[0] == '{';
}

fn bool ts_type_is_content(String t)
{
  return t.contains("string_content") || t.contains("comment_content")
      || t.contains("escape_sequence");
}

// True when a forward/backward move may cross `node` as a whole. Leaves
// (words, numbers) stay with the bracket scan; comments do too.
fn bool ts_motion_use_node(TSNode node, String t)
{
  if (t.contains("comment")) return false;
  if (t.contains("string") && !t.contains("content")) return true;
  return ts_node_named_child_count(node) > 0;
}

fn bool ts_point_in_text(TSNode node, uint p)
{
  for (TSNode cur = node; !ts_node_is_null(cur); cur = ts_node_parent(cur))
  {
    if (ts_type_is_text(ts_node_type_string(cur))
      && ts_node_start_byte(cur) <= p && p < ts_node_end_byte(cur)) return true;
  }
  return false;
}

// A node that brackets its content or has a block among its children.
fn bool ts_node_is_container(TSNode node, TextBuf* text)
{
  if (ts_bracket_at(text, ts_node_start_byte(node))) return true;
  String t = ts_node_type_string(node);
  if (ts_type_is_block(t)) return false;
  uint nc = ts_node_named_child_count(node);
  for (uint i = 0; i < nc; i++)
  {
    TSNode ch = ts_node_named_child(node, i);
    if (ts_type_is_block(ts_node_type_string(ch))) return true;
    if (ts_bracket_at(text, ts_node_start_byte(ch))) return true;
  }
  return false;
}

fn bool ts_motion_boundary(TSNode root, uint p, bool forward, TSNode* out_node)
{
  if (forward)
  {
    TSNode d = ts_node_named_descendant_for_byte_range(root, p, p);
    if (ts_node_is_null(d)) return false;
    for (TSNode cur = d; !ts_node_is_null(cur) && cur.id != root.id; cur = ts_node_parent(cur))
    {
      uint sb = ts_node_start_byte(cur);
      if (sb < p) return false;
      if (sb == p && ts_node_end_byte(cur) > p)
      {
        if (ts_type_is_content(ts_node_type_string(cur))) continue;
        *out_node = cur;
        return true;
      }
    }
    return false;
  }
  if (p == 0) return false;
  TSNode d = ts_node_named_descendant_for_byte_range(root, p - 1, p - 1);
  if (ts_node_is_null(d)) return false;
    for (TSNode cur = d; !ts_node_is_null(cur) && cur.id != root.id; cur = ts_node_parent(cur))
    {
      uint eb = ts_node_end_byte(cur);
      if (eb > p) return false;
      if (eb == p && ts_node_start_byte(cur) < p)
      {
        if (ts_type_is_content(ts_node_type_string(cur))) continue;
        *out_node = cur;
        return true;
      }
    }
  return false;
}

// Node movement for C-M-f (0), C-M-b (1), C-M-u (2), C-M-d (3).
// Returns 1 if moved, 2 if the tree handled the case with no move (up/down),
// 0 if the bracket scan should decide, negative on error.
fn int cub_ts_node_motion(long buf, long pos, int kind, long* out_pos) @export("cub_ts_node_motion")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  if (out_pos == null) return CUB_E_INVALID;
  sz len = text.len();
  if (pos < 0 || pos > (long)len) return CUB_E_RANGE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null) return 0;

  TSNode root = ts_tree_root_node(tb.tree);
  if (ts_node_is_null(root)) return 0;
  uint p = (uint)pos;

  switch (kind)
  {
    case 0: // forward
    case 1: // backward
      {
        bool forward = kind == 0;
        TSNode node;
        if (!ts_motion_boundary(root, p, forward, &node)) return 0;
        if (ts_node_has_error(node)) return 0;
        String t = ts_node_type_string(node);
        if (!ts_motion_use_node(node, t)) return 0;
        *out_pos = forward ? (long)ts_node_end_byte(node) : (long)ts_node_start_byte(node);
        return 1;
      }

    case 2: // up: start of the enclosing bracketed/block node
      {
        if (ts_node_has_error(root)) return 0;
        uint q = p < (uint)len ? p : (p > 0 ? p - 1 : 0);
        TSNode cur = ts_node_named_descendant_for_byte_range(root, q, q);
        if (ts_node_is_null(cur)) return 0;
        if (ts_point_in_text(cur, p)) return 2;
        while (!ts_node_is_null(cur))
        {
          TSNode par = ts_node_parent(cur);
          if (ts_node_is_null(par) || par.id == root.id) break;
          uint psb = ts_node_start_byte(par);
          if (psb < p && ts_node_is_container(par, text))
          {
            *out_pos = (long)psb;
            return 1;
          }
          cur = par;
        }
        return 2;
      }

    case 3: // down: into the next bracketed/block node
      {
        if (ts_node_has_error(root)) return 0;
        if (p < (uint)len)
        {
          TSNode d = ts_node_named_descendant_for_byte_range(root, p, p);
          if (!ts_node_is_null(d) && ts_point_in_text(d, p)) return 2;
        }
        TSTreeCursor cursor = ts_tree_cursor_new(root);
        defer ts_tree_cursor_delete(&cursor);
        bool done = false;
        while (!done)
        {
          TSNode node = ts_tree_cursor_current_node(&cursor);
          uint sb = ts_node_start_byte(node);
          uint eb = ts_node_end_byte(node);
          bool descend = false;
          if (eb > p)
          {
            String t = ts_node_type_string(node);
            bool text_node = ts_type_is_text(t);
            if (!text_node && node.id != root.id && sb >= p && sb < eb)
            {
              if (ts_bracket_at(text, sb))
              {
                *out_pos = (long)sb + 1;
                return 1;
              }
              if (ts_type_is_block(t))
              {
                *out_pos = (long)sb;
                return 1;
              }
              descend = true;
            }
            else if (!text_node && (sb < p || node.id == root.id))
            {
              descend = true;
            }
          }
          if (descend && ts_tree_cursor_goto_first_child(&cursor)) continue;
          while (true)
          {
            if (ts_tree_cursor_goto_next_sibling(&cursor)) break;
            if (!ts_tree_cursor_goto_parent(&cursor))
            {
              done = true;
              break;
            }
          }
        }
        return 2;
      }

    default:
      return CUB_E_INVALID;
  }
}

// Expands [start, end] to the smallest strictly larger named syntax node.
// Returns 1 if expanded, 0 if no tree or already at root.
fn int cub_ts_node_expand(long buf, long start, long end, long* out_start, long* out_end) @export("cub_ts_node_expand")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  if (out_start == null || out_end == null) return CUB_E_INVALID;
  sz len = text.len();
  if (start < 0 || end < start || end > (long)len) return CUB_E_RANGE;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null) return 0;

  TSNode root = ts_tree_root_node(tb.tree);
  TSNode cur = ts_node_named_descendant_for_byte_range(root, (uint)start, (uint)end);
  while (!ts_node_is_null(cur))
  {
    uint sb = ts_node_start_byte(cur);
    uint eb = ts_node_end_byte(cur);
    if (eb > sb && ((long)sb < start || (long)eb > end))
    {
      *out_start = (long)sb;
      *out_end = (long)eb;
      return 1;
    }
    cur = ts_node_parent(cur);
  }
  return 0;
}

fn String ts_node_type_string(TSNode node)
{
  char* p = ts_node_type(node);
  return p != null ? ((ZString)p).str_view() : "";
}

fn bool ts_is_foldable_type(String t)
{
  return t == "function_declaration" || t == "function_definition" || t == "function_statement"
      || t == "function_item" || t == "func_declaration" || t == "func_definition"
      || t == "func_def" || t == "method_declaration" || t == "method_definition"
      || t == "class_definition" || t == "decorated_definition"
      || t == "struct_declaration" || t == "struct_specifier" || t == "struct_item"
      || t == "struct_type" || t == "enum_declaration" || t == "enum_specifier"
      || t == "enum_item" || t == "union_specifier" || t == "union_item"
      || t == "bitstruct_declaration" || t == "interface_declaration"
      || t == "impl_item" || t == "trait_item" || t == "mod_item"
      || t == "macro_declaration" || t == "macro_definition"
      || t == "struct_body" || t == "enum_body" || t == "bitstruct_body"
      || t == "macro_func_body"
      || t == "block" || t == "compound_statement" || t == "compound_stmt"
      || t == "statement_block"
      || t == "do_statement" || t == "do_stmt" || t == "if_statement"
      || t == "if_stmt" || t == "if_expression" || t == "for_statement"
      || t == "for_stmt" || t == "for_expression" || t == "foreach_stmt"
      || t == "while_statement" || t == "while_stmt" || t == "while_expression"
      || t == "repeat_statement" || t == "loop_expression"
      || t == "match_statement" || t == "match_expression"
      || t == "switch_statement" || t == "switch_stmt" || t == "switch_body"
      || t == "try_statement" || t == "try_block" || t == "with_statement"
      || t == "select_statement"
      || t == "table_constructor" || t == "table" || t == "table_array_element"
      || t == "inline_table" || t == "object" || t == "array"
      || t == "initializer_list" || t == "typed_initializer_list"
      || t == "enumerator_list" || t == "field_declaration_list"
      || t == "declaration_list" || t == "enum_variant_list"
      || t == "block_mapping_pair" || t == "block_sequence_item"
      || t == "flow_mapping" || t == "flow_sequence" || t == "block_scalar"
      || t == "fenced_code_block" || t == "indented_code_block"
      || t == "section" || t == "block_quote" || t == "html_block"
      || t == "comment" || t == "block_comment" || t == "doc_comment"
      || t == "preproc_ifdef" || t == "preproc_if" || t == "preproc_elif"
      || t == "preproc_else"
      || t == "type_declaration" || t == "const_declaration"
      || t == "var_declaration" || t == "func_literal"
      || t == "composite_literal" || t == "use_declaration";
}

// Collects multi-line foldable ranges into caller buffers. Returns total count found
// (writes up to max_count entries). Skips zero-width nodes and the root node.
fn int cub_ts_fold_ranges(long buf, long* out_starts, long* out_ends, int max_count) @export("cub_ts_fold_ranges")
{
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  if (max_count < 0) return CUB_E_INVALID;
  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null || tb.tree == null) return 0;

  TSNode root = ts_tree_root_node(tb.tree);
  if (ts_node_is_null(root)) return 0;

  TSTreeCursor cursor = ts_tree_cursor_new(root);
  defer ts_tree_cursor_delete(&cursor);

  int count = 0;
  bool done = false;
  while (!done)
  {
    TSNode node = ts_tree_cursor_current_node(&cursor);
    uint sb = ts_node_start_byte(node);
    uint eb = ts_node_end_byte(node);
    TSPoint sp = ts_node_start_point(node);
    TSPoint ep = ts_node_end_point(node);
    bool multi = ep.row > sp.row;
    if (multi && node.id != root.id && eb > sb && ts_node_is_named(node))
    {
      String tname = ts_node_type_string(node);
      if (ts_is_foldable_type(tname))
      {
        long start_row = (long)sp.row;
        long end_row = (long)ep.row;
        if (ep.column == 0 && end_row > start_row) end_row -= 1;
        if (end_row > start_row)
        {
          if (count < max_count && out_starts != null && out_ends != null)
          {
            out_starts[count] = start_row;
            out_ends[count] = end_row;
          }
          count += 1;
        }
      }
    }
    if (multi && ts_tree_cursor_goto_first_child(&cursor)) continue;
    while (true)
    {
      if (ts_tree_cursor_goto_next_sibling(&cursor)) break;
      if (!ts_tree_cursor_goto_parent(&cursor))
      {
        done = true;
        break;
      }
    }
  }
  return count;
}

// Human-readable buffer/tree/grammar diagnostics for `treesit_inspect`.
fn long cub_ts_status_info(long buf, char* out, long cap) @export("cub_ts_status_info")
{
  if (cap < 0) return CUB_E_INVALID;
  TextBuf* text = api_buf(buf);
  if (text == null) return CUB_E_BAD_HANDLE;
  DString ds;
  ds.init(mem);
  defer ds.free();

  TsBuf* tb = (TsBuf*)text.ts;
  if (tb == null)
  {
    ds.append("treesit: not attached\n");
  }
  else
  {
    TsGrammar* g = tb.grammar;
    ds.appendf("language: %s (ABI %d)\n", g.name, g.abi);
    ds.appendf("grammar: %s\n", g.path);
    ds.appendf("tree: %s (gen %d, parses %d, slices %d)\n",
      tb.tree != null ? "ready" : "none", tb.gen, tb.parse_count, tb.slice_count);
    ds.appendf("state: dirty=%s parsing=%s too_large=%s budget_exceeded=%s\n",
      tb.dirty ? "true" : "false",
      tb.parsing ? "true" : "false",
      tb.too_large ? "true" : "false",
      tb.budget_exceeded ? "true" : "false");
    ds.appendf("timing: last_slice=%dus max_slice=%dus budget_drops=%d\n",
      tb.last_slice_us, tb.max_slice_us, tb.budget_drops);
    ds.appendf("query: %d patterns, %d captures, %d skipped\n",
      g.hl_pattern_count, g.hl_capture_count, g.bad_patterns.len);
    foreach (bp : g.bad_patterns)
    {
      ds.appendf("  skipped line %d (err %d): %s\n", bp.line, bp.error_type, bp.snippet);
    }
    if (g.unknown_predicates.len > 0)
    {
      ds.append("unknown predicates:");
      foreach (u : g.unknown_predicates) ds.appendf(" #%s", u);
      ds.append_char('\n');
    }
  }
  String s = ds.str_view();
  long len = (long)s.len;
  if (len <= cap && out != null && len > 0) mem::copy(out, s.ptr, (sz)len);
  return len;
}
