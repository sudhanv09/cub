module cub;
import std;

// Raw bindings to the vendored tree-sitter runtime (v0.27.3, commit a1e0746;
// see vendor/tree-sitter/VERSION). Only the subset the editor uses lives here:
// parser, tree, node, cursor, query and the language metadata queries.
//
// Every struct below mirrors lib/include/tree_sitter/api.h; test/treesit_c_test.c3
// checks the sizes, which matter because several of them are passed by value.

alias TSLanguage = void;
alias TSParser = void;
alias TSTree = void;
alias TSQuery = void;
alias TSQueryCursor = void;

const CInt TREE_SITTER_LANGUAGE_VERSION = 15;
const CInt TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION = 13;

const CInt TS_INPUT_ENCODING_UTF8 = 0;
const CInt TS_INPUT_ENCODING_UTF16LE = 1;
const CInt TS_INPUT_ENCODING_UTF16BE = 2;
const CInt TS_INPUT_ENCODING_CUSTOM = 3;

const CInt TS_SYMBOL_TYPE_REGULAR = 0;
const CInt TS_SYMBOL_TYPE_ANONYMOUS = 1;
const CInt TS_SYMBOL_TYPE_SUPERTYPE = 2;
const CInt TS_SYMBOL_TYPE_AUXILIARY = 3;

const CInt TS_QUERY_ERROR_NONE = 0;
const CInt TS_QUERY_ERROR_SYNTAX = 1;
const CInt TS_QUERY_ERROR_NODE_TYPE = 2;
const CInt TS_QUERY_ERROR_FIELD = 3;
const CInt TS_QUERY_ERROR_CAPTURE = 4;
const CInt TS_QUERY_ERROR_STRUCTURE = 5;
const CInt TS_QUERY_ERROR_LANGUAGE = 6;

const CInt TS_QUERY_PREDICATE_STEP_TYPE_DONE = 0;
const CInt TS_QUERY_PREDICATE_STEP_TYPE_CAPTURE = 1;
const CInt TS_QUERY_PREDICATE_STEP_TYPE_STRING = 2;

struct TSPoint
{
  uint row;
  uint column;
}

struct TSRange
{
  TSPoint start_point;
  TSPoint end_point;
  uint start_byte;
  uint end_byte;
}

alias TSInputReadFn = fn char*(void* payload, uint byte_index, TSPoint position, uint* bytes_read);
alias TSDecodeFn = fn uint(char* string, uint length, CInt* code_point);

struct TSInput
{
  void* payload;
  TSInputReadFn read;
  CInt encoding;
  TSDecodeFn decode;
}

struct TSParseState
{
  void* payload;
  uint current_byte_offset;
  bool has_error;
}

alias TSParseProgressFn = fn bool(TSParseState* state);

struct TSParseOptions
{
  void* payload;
  TSParseProgressFn progress_callback;
}

struct TSInputEdit
{
  uint start_byte;
  uint old_end_byte;
  uint new_end_byte;
  TSPoint start_point;
  TSPoint old_end_point;
  TSPoint new_end_point;
}

struct TSNode
{
  uint[4] context;
  void* id;
  TSTree* tree;
}

struct TSTreeCursor
{
  void* tree;
  void* id;
  uint[3] context;
}

struct TSQueryCapture
{
  TSNode node;
  uint index;
}

struct TSQueryMatch
{
  uint id;
  ushort pattern_index;
  ushort capture_count;
  TSQueryCapture* captures;
}

struct TSQueryPredicateStep
{
  CInt type;
  uint value_id;
}

struct TSLanguageMetadata
{
  char major_version;
  char minor_version;
  char patch_version;
}

// Parser

extern fn TSParser* ts_parser_new();
extern fn void ts_parser_delete(TSParser* self);
extern fn TSLanguage* ts_parser_language(TSParser* self);
extern fn bool ts_parser_set_language(TSParser* self, TSLanguage* language);
extern fn bool ts_parser_set_included_ranges(TSParser* self, TSRange* ranges, uint count);
extern fn TSRange* ts_parser_included_ranges(TSParser* self, uint* count);
extern fn TSTree* ts_parser_parse(TSParser* self, TSTree* old_tree, TSInput input);
extern fn TSTree* ts_parser_parse_with_options(TSParser* self, TSTree* old_tree, TSInput input, TSParseOptions parse_options);
extern fn void ts_parser_reset(TSParser* self);

// Tree

extern fn TSTree* ts_tree_copy(TSTree* self);
extern fn void ts_tree_delete(TSTree* self);
extern fn TSNode ts_tree_root_node(TSTree* self);
extern fn TSNode ts_tree_root_node_with_offset(TSTree* self, uint offset_bytes, TSPoint offset_extent);
extern fn TSLanguage* ts_tree_language(TSTree* self);
extern fn TSRange* ts_tree_included_ranges(TSTree* self, uint* length);
extern fn void ts_tree_edit(TSTree* self, TSInputEdit* edit);
extern fn TSRange* ts_tree_get_changed_ranges(TSTree* old_tree, TSTree* new_tree, uint* length);

// Node

extern fn char* ts_node_type(TSNode self);
extern fn uint ts_node_start_byte(TSNode self);
extern fn TSPoint ts_node_start_point(TSNode self);
extern fn uint ts_node_end_byte(TSNode self);
extern fn TSPoint ts_node_end_point(TSNode self);
extern fn char* ts_node_string(TSNode self);
extern fn bool ts_node_is_null(TSNode self);
extern fn bool ts_node_is_named(TSNode self);
extern fn bool ts_node_is_missing(TSNode self);
extern fn bool ts_node_is_extra(TSNode self);
extern fn bool ts_node_has_changes(TSNode self);
extern fn bool ts_node_has_error(TSNode self);
extern fn bool ts_node_is_error(TSNode self);
extern fn TSNode ts_node_parent(TSNode self);
extern fn TSNode ts_node_child_with_descendant(TSNode self, TSNode descendant);
extern fn TSNode ts_node_child(TSNode self, uint child_index);
extern fn char* ts_node_field_name_for_child(TSNode self, uint child_index);
extern fn char* ts_node_field_name_for_named_child(TSNode self, uint named_child_index);
extern fn uint ts_node_child_count(TSNode self);
extern fn TSNode ts_node_named_child(TSNode self, uint child_index);
extern fn uint ts_node_named_child_count(TSNode self);
extern fn TSNode ts_node_child_by_field_name(TSNode self, char* name, uint name_length);
extern fn TSNode ts_node_child_by_field_id(TSNode self, ushort field_id);
extern fn TSNode ts_node_next_sibling(TSNode self);
extern fn TSNode ts_node_prev_sibling(TSNode self);
extern fn TSNode ts_node_next_named_sibling(TSNode self);
extern fn TSNode ts_node_prev_named_sibling(TSNode self);
extern fn TSNode ts_node_first_child_for_byte(TSNode self, uint byte);
extern fn TSNode ts_node_first_named_child_for_byte(TSNode self, uint byte);
extern fn uint ts_node_descendant_count(TSNode self);
extern fn TSNode ts_node_descendant_for_byte_range(TSNode self, uint start, uint end);
extern fn TSNode ts_node_descendant_for_point_range(TSNode self, TSPoint start, TSPoint end);
extern fn TSNode ts_node_named_descendant_for_byte_range(TSNode self, uint start, uint end);
extern fn TSNode ts_node_named_descendant_for_point_range(TSNode self, TSPoint start, TSPoint end);
extern fn void ts_node_edit(TSNode* self, TSInputEdit* edit);

// Tree cursor

extern fn TSTreeCursor ts_tree_cursor_new(TSNode node);
extern fn void ts_tree_cursor_delete(TSTreeCursor* self);
extern fn void ts_tree_cursor_reset(TSTreeCursor* self, TSNode node);
extern fn void ts_tree_cursor_reset_to(TSTreeCursor* dst, TSTreeCursor* src);
extern fn TSNode ts_tree_cursor_current_node(TSTreeCursor* self);
extern fn char* ts_tree_cursor_current_field_name(TSTreeCursor* self);
extern fn ushort ts_tree_cursor_current_field_id(TSTreeCursor* self);
extern fn bool ts_tree_cursor_goto_parent(TSTreeCursor* self);
extern fn bool ts_tree_cursor_goto_next_sibling(TSTreeCursor* self);
extern fn bool ts_tree_cursor_goto_previous_sibling(TSTreeCursor* self);
extern fn bool ts_tree_cursor_goto_first_child(TSTreeCursor* self);
extern fn bool ts_tree_cursor_goto_last_child(TSTreeCursor* self);
extern fn void ts_tree_cursor_goto_descendant(TSTreeCursor* self, uint goal_descendant_index);
extern fn uint ts_tree_cursor_current_descendant_index(TSTreeCursor* self);
extern fn uint ts_tree_cursor_current_depth(TSTreeCursor* self);
extern fn long ts_tree_cursor_goto_first_child_for_byte(TSTreeCursor* self, uint goal_byte);
extern fn long ts_tree_cursor_goto_first_child_for_point(TSTreeCursor* self, TSPoint goal_point);
extern fn TSTreeCursor ts_tree_cursor_copy(TSTreeCursor* cursor);

// Query

extern fn TSQuery* ts_query_new(TSLanguage* language, char* source, uint source_len, uint* error_offset, CInt* error_type);
extern fn void ts_query_delete(TSQuery* self);
extern fn TSQuery* ts_query_copy(TSQuery* self);
extern fn uint ts_query_pattern_count(TSQuery* self);
extern fn uint ts_query_capture_count(TSQuery* self);
extern fn uint ts_query_string_count(TSQuery* self);
extern fn uint ts_query_start_byte_for_pattern(TSQuery* self, uint pattern_index);
extern fn uint ts_query_end_byte_for_pattern(TSQuery* self, uint pattern_index);
extern fn TSQueryPredicateStep* ts_query_predicates_for_pattern(TSQuery* self, uint pattern_index, uint* step_count);
extern fn bool ts_query_is_pattern_rooted(TSQuery* self, uint pattern_index);
extern fn bool ts_query_is_pattern_non_local(TSQuery* self, uint pattern_index);
extern fn bool ts_query_is_pattern_guaranteed_at_step(TSQuery* self, uint byte_offset);
extern fn char* ts_query_capture_name_for_id(TSQuery* self, uint index, uint* length);
extern fn char* ts_query_string_value_for_id(TSQuery* self, uint index, uint* length);
extern fn void ts_query_disable_capture(TSQuery* self, char* name, uint length);
extern fn void ts_query_disable_pattern(TSQuery* self, uint pattern_index);

// Query cursor

extern fn TSQueryCursor* ts_query_cursor_new();
extern fn void ts_query_cursor_delete(TSQueryCursor* self);
extern fn void ts_query_cursor_exec(TSQueryCursor* self, TSQuery* query, TSNode node);
extern fn bool ts_query_cursor_did_exceed_match_limit(TSQueryCursor* self);
extern fn uint ts_query_cursor_match_limit(TSQueryCursor* self);
extern fn void ts_query_cursor_set_match_limit(TSQueryCursor* self, uint limit);
extern fn bool ts_query_cursor_set_byte_range(TSQueryCursor* self, uint start_byte, uint end_byte);
extern fn bool ts_query_cursor_set_point_range(TSQueryCursor* self, TSPoint start_point, TSPoint end_point);
extern fn bool ts_query_cursor_next_match(TSQueryCursor* self, TSQueryMatch* match);
extern fn void ts_query_cursor_remove_match(TSQueryCursor* self, uint match_id);
extern fn bool ts_query_cursor_next_capture(TSQueryCursor* self, TSQueryMatch* match, uint* capture_index);

// Language metadata

extern fn uint ts_language_abi_version(TSLanguage* self);
extern fn bool ts_language_is_parseable(TSLanguage* self);
extern fn uint ts_language_symbol_count(TSLanguage* self);
extern fn uint ts_language_state_count(TSLanguage* self);
extern fn ushort ts_language_symbol_for_name(TSLanguage* self, char* string, uint length, bool is_named);
extern fn uint ts_language_field_count(TSLanguage* self);
extern fn char* ts_language_field_name_for_id(TSLanguage* self, ushort id);
extern fn ushort ts_language_field_id_for_name(TSLanguage* self, char* name, uint name_length);
extern fn char* ts_language_symbol_name(TSLanguage* self, ushort symbol);
extern fn CInt ts_language_symbol_type(TSLanguage* self, ushort symbol);
extern fn TSLanguageMetadata* ts_language_metadata(TSLanguage* self);
