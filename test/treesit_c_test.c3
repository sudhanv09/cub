module cub;
import std;
import std::core::dstring;
import libc;

// Bindings check for the vendored tree-sitter runtime and the queries under
// queries/. Grammars are the ones compiled into cub, else loaded from CUB_GRAMMAR_DIR,
// $XDG_DATA_HOME/cub/grammars, $HOME/.local/share/cub/grammars, and /usr/lib64; a missing one is
// reported and skipped so a partial system installation is still useful.

fn void test_treesit_binding_sizes() @test
{
  assert(TSPoint::size == 8, "TSPoint is two uint32");
  assert(TSRange::size == 24, "TSRange layout");
  assert(TSInput::size == 32, "TSInput layout");
  assert(TSParseState::size == 16, "TSParseState layout");
  assert(TSParseOptions::size == 16, "TSParseOptions layout");
  assert(TSInputEdit::size == 36, "TSInputEdit layout");
  assert(TSNode::size == 32, "TSNode layout");
  assert(TSTreeCursor::size == 32, "TSTreeCursor layout");
  assert(TSQueryCapture::size == 40, "TSQueryCapture layout");
  assert(TSQueryMatch::size == 16, "TSQueryMatch layout");
  assert(TSQueryPredicateStep::size == 8, "TSQueryPredicateStep layout");
  assert(TSLanguageMetadata::size == 3, "TSLanguageMetadata layout");
}

// ---------------------------------------------------------------------------
// Parsing helpers

struct TreesitInput
{
  char* ptr;
  uint len;
}

fn char* ts_test_read(void* payload, uint byte_index, TSPoint position, uint* bytes_read)
{
  (void)position;
  TreesitInput* in = (TreesitInput*)payload;
  if (byte_index >= in.len)
  {
    *bytes_read = 0;
    return in.ptr;
  }
  *bytes_read = in.len - byte_index;
  return in.ptr + byte_index;
}

fn TSInput ts_test_input(TreesitInput* in)
{
  TSInput input;
  input.payload = in;
  input.read = &ts_test_read;
  input.encoding = TS_INPUT_ENCODING_UTF8;
  input.decode = null;
  return input;
}

fn bool ts_test_same_tree(TSTree* a, TSTree* b)
{
  char* sa = ts_node_string(ts_tree_root_node(a));
  defer libc::free(sa);
  char* sb = ts_node_string(ts_tree_root_node(b));
  defer libc::free(sb);
  return libc::strcmp((ZString)sa, (ZString)sb) == 0;
}

// The C3 test runner captures io::printfn output from passing tests, so
// skip notices go straight to libc's stdout to stay visible.
fn void ts_test_skip(String lang, String reason)
{
  @pool()
  {
    String msg = string::tformat("treesit: skipping %s: %s", lang, reason);
    (void)libc::fwrite(msg.ptr, 1, (usz)msg.len, libc::stdout());
    (void)libc::putchar('\n');
    (void)libc::fflush(libc::stdout());
  };
}

// ---------------------------------------------------------------------------
// Grammar loading

alias TreesitLanguageFn = fn TSLanguage*();

fn bool ts_test_load_grammar(String query_name, String file_name, void** handle_out, TSLanguage** lang_out)
{
  *lang_out = ts_builtin_language(query_name);
  if (*lang_out != null)
  {
    *handle_out = libc::dlopen(null, libc::RTLD_NOW); // cub itself: callers close a handle
    return true;
  }
  @pool()
  {
    String[4] dirs;
    int nd = 0;
    ZString val = libc::getenv("CUB_GRAMMAR_DIR");
    if (val != null && val.str_view().len > 0) dirs[nd++] = val.str_view();
    val = libc::getenv("XDG_DATA_HOME");
    if (val != null && val.str_view().len > 0)
    {
      dirs[nd++] = string::tformat("%s/cub/grammars", val.str_view());
    }
    val = libc::getenv("HOME");
    if (val != null && val.str_view().len > 0)
    {
      dirs[nd++] = string::tformat("%s/.local/share/cub/grammars", val.str_view());
    }
    dirs[nd++] = "/usr/lib64";

    String[6] suffixes = { "", ".15", ".14", ".16", ".13", ".0" };
    foreach (dir : dirs[:nd])
    {
      foreach (suffix : suffixes)
      {
        String path = string::tformat("%s/libtree-sitter-%s.so%s", dir, file_name, suffix);
        void* handle = libc::dlopen(path.zstr_tcopy(), libc::RTLD_NOW | libc::RTLD_LOCAL);
        if (handle == null) continue;
        String symbol = string::tformat("tree_sitter_%s", query_name);
        void* proc = libc::dlsym(handle, symbol.zstr_tcopy());
        if (proc == null)
        {
          (void)libc::dlclose(handle);
          io::eprintfn("treesit: %s: grammar %s has no %s", query_name, path, symbol);
          unreachable("grammar has no language symbol");
        }
        TreesitLanguageFn get_lang = (TreesitLanguageFn)proc;
        *handle_out = handle;
        *lang_out = get_lang();
        return true;
      }
    }
  };
  return false;
}

// ---------------------------------------------------------------------------
// Query inspection and predicate evaluation

fn bool ts_test_capture_allowed(String name, bool markdown)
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
  String[] allowed = {
    "comment", "doc_comment", "keyword", "string", "escape", "number",
    "constant", "function", "builtin", "type", "variable", "parameter",
    "property", "operator", "punctuation", "module", "attribute", "tag", "label",
  };
  foreach (a : allowed)
  {
    if (base == a) return true;
  }
  if (!markdown) return false;
  return base == "heading" || base == "emphasis" || base == "strong" || base == "code" || base == "link";
}

fn bool ts_test_predicate_allowed(String name)
{
  return name == "eq?" || name == "any-of?" || name == "lua-match?"
      || name == "not-eq?" || name == "not-any-of?" || name == "not-lua-match?";
}

fn void ts_test_check_query_rules(TSQuery* q, String lang, bool markdown)
{
  uint captures = ts_query_capture_count(q);
  for (uint i = 0; i < captures; i++)
  {
    uint len = 0;
    char* ptr = ts_query_capture_name_for_id(q, i, &len);
    String name = (String)ptr[:len];
    assert(ts_test_capture_allowed(name, markdown), "%s: disallowed capture @%s", lang, name);
  }
  uint patterns = ts_query_pattern_count(q);
  for (uint p = 0; p < patterns; p++)
  {
    uint steps = 0;
    TSQueryPredicateStep* step = ts_query_predicates_for_pattern(q, p, &steps);
    bool expect_name = true;
    for (uint i = 0; i < steps; i++)
    {
      if (step[i].type == TS_QUERY_PREDICATE_STEP_TYPE_DONE)
      {
        expect_name = true;
        continue;
      }
      if (!expect_name) continue;
      assert(step[i].type == TS_QUERY_PREDICATE_STEP_TYPE_STRING, "%s: predicate does not start with a name", lang);
      uint len = 0;
      char* ptr = ts_query_string_value_for_id(q, step[i].value_id, &len);
      String name = (String)ptr[:len];
      assert(ts_test_predicate_allowed(name), "%s: disallowed predicate #%s", lang, name);
      expect_name = false;
    }
  }
}

fn bool ts_test_class_esc(char e, char c)
{
  switch (e)
  {
    case 'd': return c >= '0' && c <= '9';
    case 'a': return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    case 'w': return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    case 's': return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
    case 'l': return c >= 'a' && c <= 'z';
    case 'u': return c >= 'A' && c <= 'Z';
    case 'x': return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
    default: return c == e;
  }
}

fn sz ts_test_class_end(String pat, sz p)
{
  sz i = p + 1;
  if (i < pat.len && pat[i] == '^') i++;
  if (i < pat.len && pat[i] == ']') i++;
  while (i < pat.len && pat[i] != ']') i++;
  return i < pat.len ? i + 1 : pat.len;
}

fn sz ts_test_item_end(String pat, sz p)
{
  if (p >= pat.len) return p;
  if (pat[p] == '[') return ts_test_class_end(pat, p);
  if (pat[p] == '%' && p + 1 < pat.len) return p + 2;
  return p + 1;
}

fn bool ts_test_class_accepts(char c, String pat, sz p, sz q)
{
  sz stop = q > 0 && pat[q - 1] == ']' ? q - 1 : q;
  sz i = p + 1;
  bool negate = false;
  if (i < stop && pat[i] == '^')
  {
    negate = true;
    i++;
  }
  bool hit = false;
  while (i < stop)
  {
    char a = pat[i];
    if (a == '%' && i + 1 < stop)
    {
      if (ts_test_class_esc(pat[i + 1], c)) hit = true;
      i += 2;
      continue;
    }
    if (i + 2 < stop && pat[i + 1] == '-')
    {
      if (c >= a && c <= pat[i + 2]) hit = true;
      i += 3;
      continue;
    }
    if (c == a) hit = true;
    i++;
  }
  return negate ? !hit : hit;
}

fn bool ts_test_item_accepts(char c, String pat, sz p)
{
  char a = pat[p];
  if (a == '.') return true;
  if (a == '[') return ts_test_class_accepts(c, pat, p, ts_test_class_end(pat, p));
  if (a == '%' && p + 1 < pat.len) return ts_test_class_esc(pat[p + 1], c);
  return c == a;
}

fn bool ts_test_lua_match_at(String text, sz ti, String pat, sz pi)
{
  if (pi >= pat.len) return true;
  if (pat[pi] == '$' && pi + 1 == pat.len) return ti == text.len;
  sz after = ts_test_item_end(pat, pi);
  char quant = after < pat.len ? pat[after] : 0;
  if (quant == '*')
  {
    sz max = ti;
    while (max < text.len && ts_test_item_accepts(text[max], pat, pi)) max++;
    sz k = max;
    while (true)
    {
      if (ts_test_lua_match_at(text, k, pat, after + 1)) return true;
      if (k == ti) break;
      k--;
    }
    return false;
  }
  if (quant == '+')
  {
    if (ti >= text.len || !ts_test_item_accepts(text[ti], pat, pi)) return false;
    sz max = ti + 1;
    while (max < text.len && ts_test_item_accepts(text[max], pat, pi)) max++;
    sz k = max;
    while (true)
    {
      if (ts_test_lua_match_at(text, k, pat, after + 1)) return true;
      if (k == ti + 1) break;
      k--;
    }
    return false;
  }
  if (quant == '?')
  {
    if (ti < text.len && ts_test_item_accepts(text[ti], pat, pi)
        && ts_test_lua_match_at(text, ti + 1, pat, after + 1)) return true;
    return ts_test_lua_match_at(text, ti, pat, after + 1);
  }
  if (quant == '-')
  {
    sz k = ti;
    while (true)
    {
      if (ts_test_lua_match_at(text, k, pat, after + 1)) return true;
      if (k >= text.len || !ts_test_item_accepts(text[k], pat, pi)) return false;
      k++;
    }
  }
  if (ti < text.len && ts_test_item_accepts(text[ti], pat, pi))
  {
    return ts_test_lua_match_at(text, ti + 1, pat, after);
  }
  return false;
}

fn bool ts_test_lua_match(String text, String pat)
{
  if (pat.len > 0 && pat[0] == '^') return ts_test_lua_match_at(text, 0, pat, 1);
  for (sz i = 0; i <= text.len; i++)
  {
    if (ts_test_lua_match_at(text, i, pat, 0)) return true;
  }
  return false;
}

fn void ts_test_find_capture(TSQueryMatch* match, uint capture_id, TSNode* node, bool* found)
{
  for (ushort i = 0; i < match.capture_count; i++)
  {
    if (match.captures[i].index == capture_id)
    {
      *node = match.captures[i].node;
      *found = true;
      return;
    }
  }
}

fn bool ts_test_arg_text(TSQuery* q, TSQueryMatch* match, char* text, TSQueryPredicateStep arg, String* out)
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
    TSNode node;
    bool found = false;
    ts_test_find_capture(match, arg.value_id, &node, &found);
    if (!found) return false;
    uint start = ts_node_start_byte(node);
    uint end = ts_node_end_byte(node);
    *out = (String)text[start:end - start];
    return true;
  }
  return false;
}

fn bool ts_test_predicates_pass(TSQuery* q, uint pattern, TSQueryMatch* match, char* text)
{
  uint step_count = 0;
  TSQueryPredicateStep* steps = ts_query_predicates_for_pattern(q, pattern, &step_count);
  uint i = 0;
  while (i < step_count)
  {
    assert(steps[i].type == TS_QUERY_PREDICATE_STEP_TYPE_STRING, "predicate must start with a name");
    uint name_len = 0;
    char* name_ptr = ts_query_string_value_for_id(q, steps[i].value_id, &name_len);
    String name = (String)name_ptr[:name_len];
    i++;
    TSQueryPredicateStep[128] args;
    uint nargs = 0;
    while (i < step_count && steps[i].type != TS_QUERY_PREDICATE_STEP_TYPE_DONE)
    {
      assert(nargs < args.len, "too many predicate arguments");
      args[nargs++] = steps[i++];
    }
    if (i < step_count) i++;

    bool negated = name == "not-eq?" || name == "not-any-of?" || name == "not-lua-match?";
    bool ok = true;
    if (name == "eq?" || name == "not-eq?")
    {
      assert(nargs == 2, "eq? takes two arguments");
      String a, b;
      if (!ts_test_arg_text(q, match, text, args[0], &a)
          || !ts_test_arg_text(q, match, text, args[1], &b)) continue;
      ok = a == b;
    }
    else if (name == "any-of?" || name == "not-any-of?")
    {
      assert(nargs >= 2, "any-of? takes a capture and values");
      String a;
      if (!ts_test_arg_text(q, match, text, args[0], &a)) continue;
      ok = false;
      for (uint k = 1; k < nargs; k++)
      {
        String v;
        if (ts_test_arg_text(q, match, text, args[k], &v) && a == v)
        {
          ok = true;
          break;
        }
      }
    }
    else if (name == "lua-match?" || name == "not-lua-match?")
    {
      assert(nargs == 2, "lua-match? takes a capture and a pattern");
      String a, pat;
      if (!ts_test_arg_text(q, match, text, args[0], &a)
          || !ts_test_arg_text(q, match, text, args[1], &pat)) continue;
      ok = ts_test_lua_match(a, pat);
    }
    else
    {
      unreachable("unknown query predicate");
    }
    if (negated) ok = !ok;
    if (!ok) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Query execution and language fixtures

struct TreesitTokenExpect
{
  String token;
  String capture;
}

struct TreesitCapture
{
  void* id;
  uint start;
  uint end;
  uint pattern;
  String name;
}

struct TreesitLangCase
{
  String query_name;
  String grammar_file;
  String sample;
  TreesitTokenExpect[] expects;
}

fn long ts_test_find_token(String hay, String needle)
{
  if (needle.len == 0 || needle.len > hay.len) return -1;
  for (sz i = 0; i + needle.len <= hay.len; i++)
  {
    bool same = true;
    for (sz j = 0; j < needle.len; j++)
    {
      if (hay[i + j] != needle[j])
      {
        same = false;
        break;
      }
    }
    if (same) return (long)i;
  }
  return -1;
}

fn void ts_test_check_language(TreesitLangCase c)
{
  void* handle = null;
  TSLanguage* lang = null;
  if (!ts_test_load_grammar(c.query_name, c.grammar_file, &handle, &lang))
  {
    ts_test_skip(c.query_name, "grammar not found");
    return;
  }
  defer (void)libc::dlclose(handle);

  assert(lang != null);
  uint abi = ts_language_abi_version(lang);
  assert(abi >= (uint)TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION && abi <= (uint)TREE_SITTER_LANGUAGE_VERSION,
    "%s: grammar ABI %d is not supported", c.query_name, abi);
  assert(ts_language_symbol_name(lang, 1) != null, "%s: symbol name table", c.query_name);

  char[] query_source;
  @pool()
  {
    String path = string::tformat("queries/%s/highlights.scm", c.query_name);
    char[]? loaded = file::load(mem, path);
    if (catch loaded)
    {
      io::eprintfn("treesit: cannot read %s", path);
      unreachable("cannot read query file");
    }
    query_source = loaded;
  };
  defer free(query_source);

  uint error_offset = 0;
  CInt error_type = TS_QUERY_ERROR_NONE;
  TSQuery* query = ts_query_new(lang, query_source.ptr, (uint)query_source.len, &error_offset, &error_type);
  if (query == null)
  {
    uint line = 1;
    uint at = error_offset < query_source.len ? error_offset : query_source.len;
    for (uint i = 0; i < at; i++) if (query_source[i] == '\n') line++;
    io::eprintfn("treesit: %s: queries/%s/highlights.scm failed at offset %d (line %d), error %d",
      c.query_name, c.query_name, error_offset, line, error_type);
    unreachable("query failed to compile");
  }
  defer ts_query_delete(query);

  bool markdown = c.query_name == "markdown" || c.query_name == "markdown_inline";
  ts_test_check_query_rules(query, c.query_name, markdown);

  TSParser* parser = ts_parser_new();
  defer ts_parser_delete(parser);
  assert(ts_parser_set_language(parser, lang), "%s: cannot set language", c.query_name);

  TreesitInput input = { .ptr = c.sample.ptr, .len = (uint)c.sample.len };
  TSInput ts_input = ts_test_input(&input);
  TSTree* tree = ts_parser_parse(parser, null, ts_input);
  assert(tree != null, "%s: parse failed", c.query_name);
  defer ts_tree_delete(tree);

  TSQueryCursor* cursor = ts_query_cursor_new();
  defer ts_query_cursor_delete(cursor);
  assert(ts_query_cursor_set_byte_range(cursor, 0, (uint)c.sample.len), "%s: byte range", c.query_name);
  ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree));

  TreesitCapture[256] captures;
  int count = 0;
  TSQueryMatch match;
  while (ts_query_cursor_next_match(cursor, &match))
  {
    if (!ts_test_predicates_pass(query, match.pattern_index, &match, c.sample.ptr)) continue;
    for (ushort i = 0; i < match.capture_count; i++)
    {
      TSQueryCapture capture = match.captures[i];
      uint name_len = 0;
      char* name_ptr = ts_query_capture_name_for_id(query, capture.index, &name_len);
      String name = (String)name_ptr[:name_len];
      uint start = ts_node_start_byte(capture.node);
      uint end = ts_node_end_byte(capture.node);
      bool replaced = false;
      for (int k = 0; k < count; k++)
      {
        if (captures[k].id != capture.node.id) continue;
        if (match.pattern_index >= captures[k].pattern)
        {
          captures[k].start = start;
          captures[k].end = end;
          captures[k].pattern = match.pattern_index;
          captures[k].name = name;
        }
        replaced = true;
        break;
      }
      if (replaced) continue;
      assert(count < captures.len, "%s: too many captures", c.query_name);
      captures[count++] = {
        .id = capture.node.id,
        .start = start,
        .end = end,
        .pattern = match.pattern_index,
        .name = name,
      };
    }
  }

  foreach (expect : c.expects)
  {
    long at = ts_test_find_token(c.sample, expect.token);
    assert(at >= 0, "%s: test sample lacks token '%s'", c.query_name, expect.token);
    uint token_start = (uint)at;
    uint token_end = (uint)(at + expect.token.len);
    bool found = false;
    for (int k = 0; k < count; k++)
    {
      if (captures[k].name == expect.capture
          && captures[k].start <= token_start && captures[k].end >= token_end)
      {
        found = true;
        break;
      }
    }
    assert(found, "%s: expected @%s on '%s'", c.query_name, expect.capture, expect.token);
  }
}

// ---------------------------------------------------------------------------
// Queries for every language in the 0.5.0 set

fn void test_treesit_queries() @test
{
  TreesitTokenExpect[] lua_expects = {
    { "-- note here", "comment" },
    { "local", "keyword" },
    { "function", "keyword" },
    { "greet", "function" },
    { "name", "parameter" },
    { "\"hello\"", "string" },
    { "print", "builtin" },
    { "42", "number" },
    { "end", "keyword" },
  };
  TreesitTokenExpect[] c_expects = {
    { "/* note */", "comment" },
    { "int", "type" },
    { "add", "function" },
    { "value", "parameter" },
    { "return", "keyword" },
    { "\"hi\"", "string" },
    { "const", "keyword" },
  };
  TreesitTokenExpect[] c3_expects = {
    { "// note", "comment" },
    { "fn", "keyword" },
    { "int", "type" },
    { "add", "function" },
    { "value", "parameter" },
    { "42", "number" },
    { "\"hi\"", "string" },
    { "String", "type" },
    { "return", "keyword" },
  };
  TreesitTokenExpect[] json_expects = {
    { "// note", "comment" },
    { "\"host\"", "property" },
    { "\"localhost\"", "string" },
    { "8080", "number" },
    { "true", "constant" },
  };
  TreesitTokenExpect[] toml_expects = {
    { "# note", "comment" },
    { "server", "module" },
    { "host", "property" },
    { "\"localhost\"", "string" },
    { "8080", "number" },
    { "true", "constant" },
  };
  TreesitTokenExpect[] yaml_expects = {
    { "# note", "comment" },
    { "name", "property" },
    { "\"alice\"", "string" },
    { "3", "number" },
    { "true", "constant" },
  };
  TreesitTokenExpect[] markdown_expects = {
    { "#", "punctuation" },
    { "Title", "heading" },
    { "lua", "attribute" },
    { "print(1)", "code" },
  };
  TreesitTokenExpect[] markdown_inline_expects = {
    { "*em*", "emphasis" },
    { "**strong**", "strong" },
    { "`code`", "code" },
    { "https://example.com", "string" },
    { "<b>", "tag" },
  };
  TreesitTokenExpect[] python_expects = {
    { "# note", "comment" },
    { "def", "keyword" },
    { "add", "function" },
    { "value", "parameter" },
    { "int", "type" },
    { "\"hi\"", "string" },
    { "return", "keyword" },
    { "1", "number" },
  };
  TreesitTokenExpect[] rust_expects = {
    { "// note", "comment" },
    { "fn", "keyword" },
    { "add", "function" },
    { "value", "parameter" },
    { "i32", "type" },
    { "\"hi\"", "string" },
    { "return", "keyword" },
    { "1", "number" },
  };
  TreesitTokenExpect[] go_expects = {
    { "// note", "comment" },
    { "package", "keyword" },
    { "main", "module" },
    { "func", "keyword" },
    { "add", "function" },
    { "value", "parameter" },
    { "int", "type" },
    { "\"hi\"", "string" },
    { "return", "keyword" },
    { "1", "number" },
  };

  TreesitLangCase[] cases = {
    {
      .query_name = "lua", .grammar_file = "lua",
      .sample = "-- note here\nlocal function greet(name)\n  local msg = \"hello\"\n  print(msg, 42)\nend\n",
      .expects = lua_expects,
    },
    {
      .query_name = "c", .grammar_file = "c",
      .sample = "/* note */\nint add(int value) { return value; }\nconst char *s = \"hi\";\n",
      .expects = c_expects,
    },
    {
      .query_name = "c3", .grammar_file = "c3",
      .sample = "// note\nfn int add(int value)\n{\n  int x = 42;\n  String s = \"hi\";\n  return value;\n}\n",
      .expects = c3_expects,
    },
    {
      .query_name = "json", .grammar_file = "json",
      .sample = "// note\n{ \"host\": \"localhost\", \"port\": 8080, \"enabled\": true }\n",
      .expects = json_expects,
    },
    {
      .query_name = "toml", .grammar_file = "toml",
      .sample = "# note\n[server]\nhost = \"localhost\"\nport = 8080\nenabled = true\n",
      .expects = toml_expects,
    },
    {
      .query_name = "yaml", .grammar_file = "yaml",
      .sample = "# note\nname: \"alice\"\ncount: 3\nenabled: true\n",
      .expects = yaml_expects,
    },
    {
      .query_name = "markdown", .grammar_file = "markdown",
      .sample = "# Title\n\n[link](https://example.com)\n\n```lua\nprint(1)\n```\n",
      .expects = markdown_expects,
    },
    {
      .query_name = "markdown_inline", .grammar_file = "markdown-inline",
      .sample = "*em* **strong** `code` [x](https://example.com) <b>\n",
      .expects = markdown_inline_expects,
    },
    {
      .query_name = "python", .grammar_file = "python",
      .sample = "# note\ndef add(value: int) -> int:\n    text = \"hi\"\n    return value + 1\n",
      .expects = python_expects,
    },
    {
      .query_name = "rust", .grammar_file = "rust",
      .sample = "// note\nfn add(value: i32) -> i32 {\n    let text = \"hi\";\n    return value + 1;\n}\n",
      .expects = rust_expects,
    },
    {
      .query_name = "go", .grammar_file = "go",
      .sample = "// note\npackage main\n\nfunc add(value int) int {\n\ttext := \"hi\"\n\treturn value + 1\n}\n",
      .expects = go_expects,
    },
  };
  foreach (c : cases) ts_test_check_language(c);
}

// ---------------------------------------------------------------------------
// Parsing with a progress callback: stop, resume, compare with a fresh parse

struct TreesitProgress
{
  uint calls;
  uint stop_at;
}

fn bool ts_test_progress(TSParseState* state)
{
  TreesitProgress* p = (TreesitProgress*)state.payload;
  p.calls++;
  return p.calls >= p.stop_at;
}

fn void test_treesit_progress_callback() @test
{
  void* handle = null;
  TSLanguage* lang = null;
  if (!ts_test_load_grammar("lua", "lua", &handle, &lang))
  {
    ts_test_skip("lua", "progress callback grammar not found");
    return;
  }
  defer (void)libc::dlclose(handle);

  DString big = dstring::new(mem);
  defer big.free();
  for (int i = 0; i < 200; i++) big.append("local value = 1\n");
  String text = big.str_view();
  TreesitInput input = { .ptr = text.ptr, .len = (uint)text.len };
  TSInput ts_input = ts_test_input(&input);

  TSParser* parser = ts_parser_new();
  defer ts_parser_delete(parser);
  assert(ts_parser_set_language(parser, lang));

  TreesitProgress progress = { .calls = 0, .stop_at = 1 };
  TSParseOptions options = { .payload = &progress, .progress_callback = &ts_test_progress };
  TSTree* partial = ts_parser_parse_with_options(parser, null, ts_input, options);
  assert(partial == null, "first slice should be canceled");
  assert(progress.calls == 1, "callback should have fired once");
  defer if (partial != null) ts_tree_delete(partial);

  progress.stop_at = 3;
  TSTree* second = ts_parser_parse_with_options(parser, null, ts_input, options);
  assert(second == null, "second slice should be canceled");
  assert(progress.calls == 3, "callback should have fired twice more");

  progress.stop_at = 1_000_000;
  TSTree* tree = ts_parser_parse_with_options(parser, null, ts_input, options);
  assert(tree != null, "resuming should finish the parse");
  defer ts_tree_delete(tree);
  assert(progress.calls > 3, "callback must run during the finish");

  TSParser* fresh_parser = ts_parser_new();
  defer ts_parser_delete(fresh_parser);
  assert(ts_parser_set_language(fresh_parser, lang));
  TSTree* fresh = ts_parser_parse(fresh_parser, null, ts_input);
  assert(fresh != null);
  defer ts_tree_delete(fresh);
  assert(ts_test_same_tree(tree, fresh), "resumed parse differs from a fresh parse");
}

// ---------------------------------------------------------------------------
// Incremental reparse after an edit

fn void test_treesit_incremental_edit() @test
{
  void* handle = null;
  TSLanguage* lang = null;
  if (!ts_test_load_grammar("lua", "lua", &handle, &lang))
  {
    ts_test_skip("lua", "incremental edit grammar not found");
    return;
  }
  defer (void)libc::dlclose(handle);

  String original = "local function add(a, b)\n  return a + b\nend\n";
  String insert = "local extra = 10\n";
  assert(original.len + insert.len <= 256);
  char[256] content_storage;
  char[] content = content_storage[:256];
  mem::copy(content.ptr, original.ptr, original.len);
  uint new_len = (uint)(insert.len + original.len);

  uint rows = 0;
  uint cols = 0;
  foreach (c : insert)
  {
    if (c == '\n')
    {
      rows++;
      cols = 0;
    }
    else
    {
      cols++;
    }
  }

  TreesitInput input = { .ptr = content.ptr, .len = (uint)original.len };
  TSInput ts_input = ts_test_input(&input);

  TSParser* parser = ts_parser_new();
  defer ts_parser_delete(parser);
  assert(ts_parser_set_language(parser, lang));
  TSTree* old_tree = ts_parser_parse(parser, null, ts_input);
  assert(old_tree != null);
  defer ts_tree_delete(old_tree);

  libc::memmove(content.ptr + insert.len, content.ptr, (usz)original.len);
  mem::copy(content.ptr, insert.ptr, insert.len);
  input.len = new_len;
  TSInputEdit edit;
  edit.start_byte = 0;
  edit.old_end_byte = 0;
  edit.new_end_byte = (uint)insert.len;
  edit.start_point.row = 0;
  edit.start_point.column = 0;
  edit.old_end_point = edit.start_point;
  edit.new_end_point.row = rows;
  edit.new_end_point.column = cols;
  ts_tree_edit(old_tree, &edit);

  TSTree* edited = ts_parser_parse(parser, old_tree, ts_input);
  assert(edited != null);
  defer ts_tree_delete(edited);

  TSParser* fresh_parser = ts_parser_new();
  defer ts_parser_delete(fresh_parser);
  assert(ts_parser_set_language(fresh_parser, lang));
  TSTree* fresh = ts_parser_parse(fresh_parser, null, ts_input);
  assert(fresh != null);
  defer ts_tree_delete(fresh);

  assert(ts_test_same_tree(edited, fresh), "incremental tree differs from a fresh parse");
}

// ---------------------------------------------------------------------------
// Tree cursor and included ranges

fn void test_treesit_cursor_and_included_ranges() @test
{
  void* handle = null;
  TSLanguage* lang = null;
  if (!ts_test_load_grammar("lua", "lua", &handle, &lang))
  {
    ts_test_skip("lua", "cursor/included ranges grammar not found");
    return;
  }
  defer (void)libc::dlclose(handle);

  String sample = "local a = 1\nlocal b = 2\nreturn a + b\n";
  TreesitInput input = { .ptr = sample.ptr, .len = (uint)sample.len };
  TSInput ts_input = ts_test_input(&input);

  TSParser* parser = ts_parser_new();
  defer ts_parser_delete(parser);
  assert(ts_parser_set_language(parser, lang));

  TSRange range;
  range.start_point.row = 0;
  range.start_point.column = 0;
  range.end_point.row = 0;
  range.end_point.column = 5;
  range.start_byte = 0;
  range.end_byte = 5;
  assert(ts_parser_set_included_ranges(parser, &range, 1), "included ranges rejected");
  uint range_count = 0;
  TSRange* ranges = ts_parser_included_ranges(parser, &range_count);
  assert(range_count == 1 && ranges != null, "included ranges readback");
  assert(ranges[0].start_byte == 0 && ranges[0].end_byte == 5 && ranges[0].end_point.column == 5, "included range fields");
  assert(ts_parser_set_included_ranges(parser, &range, 0), "clear included ranges");

  TSTree* tree = ts_parser_parse(parser, null, ts_input);
  assert(tree != null, "parse with included range");
  defer ts_tree_delete(tree);

  TSNode root = ts_tree_root_node(tree);
  TSTreeCursor cursor = ts_tree_cursor_new(root);
  defer ts_tree_cursor_delete(&cursor);
  assert(ts_tree_cursor_goto_first_child(&cursor), "cursor first child");
  TSNode first = ts_tree_cursor_current_node(&cursor);
  assert(!ts_node_is_null(first));
  assert(ts_tree_cursor_goto_next_sibling(&cursor), "cursor next sibling");
  TSNode second = ts_tree_cursor_current_node(&cursor);
  assert(ts_node_start_byte(second) > ts_node_start_byte(first), "sibling order");
  assert(ts_tree_cursor_goto_previous_sibling(&cursor), "cursor previous sibling");
  assert(ts_tree_cursor_current_descendant_index(&cursor) > 0, "descendant index");

  TSTreeCursor copy = ts_tree_cursor_copy(&cursor);
  defer ts_tree_cursor_delete(&copy);
  assert(ts_tree_cursor_current_depth(&copy) == ts_tree_cursor_current_depth(&cursor), "cursor copy depth");

  assert(ts_tree_cursor_goto_parent(&cursor), "cursor parent");
  TSNode back = ts_tree_cursor_current_node(&cursor);
  assert(back.id == root.id, "cursor returned to root");

  ts_tree_cursor_reset(&cursor, root);
  long child = ts_tree_cursor_goto_first_child_for_byte(&cursor, ts_node_start_byte(second));
  assert(child >= 0, "cursor child for byte");
}

// ---------------------------------------------------------------------------
// Markdown injection query

fn void test_treesit_markdown_injections() @test
{
  void* handle = null;
  TSLanguage* lang = null;
  if (!ts_test_load_grammar("markdown", "markdown", &handle, &lang))
  {
    ts_test_skip("markdown", "injection query grammar not found");
    return;
  }
  defer (void)libc::dlclose(handle);

  char[] source;
  @pool()
  {
    char[]? loaded = file::load(mem, "queries/markdown/injections.scm");
    if (catch loaded)
    {
      io::eprintfn("treesit: cannot read queries/markdown/injections.scm");
      unreachable("cannot read injections query");
    }
    source = loaded;
  };
  defer free(source);

  uint error_offset = 0;
  CInt error_type = TS_QUERY_ERROR_NONE;
  TSQuery* query = ts_query_new(lang, source.ptr, (uint)source.len, &error_offset, &error_type);
  if (query == null)
  {
    io::eprintfn("treesit: markdown injections failed at offset %d, error %d", error_offset, error_type);
    unreachable("injections query failed to compile");
  }
  defer ts_query_delete(query);
  assert(ts_query_pattern_count(query) >= 2, "markdown injections should cover inline and fenced code");
}
