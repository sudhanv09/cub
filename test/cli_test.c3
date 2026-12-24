module cub;
import std;

fn String cli_files(Cli* cli) @private => string::join(tmem, cli.files.array_view(), " ");

fn void test_cli_parse() @test => @pool()
{
  Cli cli;
  assert(cli_parse({}, &cli) == "" && cli.action == OPEN && cli.files.len() == 0);
  assert(cli_parse({ "+3", "a", "--clean", "b:1:2", "" }, &cli) == "" && cli.clean);
  assert(cli_files(&cli) == "+3 a b:1:2 ", "got '%s'", cli_files(&cli));

  assert(cli_parse({ "--init", "x.lua", "a" }, &cli) == "" && cli.init == "x.lua" && !cli.clean);
  assert(cli_parse({ "--init=x.lua" }, &cli) == "" && cli.init == "x.lua");
  assert(cli_parse({ "--init" }, &cli) != "");
  assert(cli_parse({ "--init=" }, &cli) != "");
  assert(cli_parse({ "--init", "x", "--clean" }, &cli) != "");

  assert(cli_parse({ "a", "--version", "--nope" }, &cli) == "" && cli.action == VERSION);
  assert(cli_parse({ "-h" }, &cli) == "" && cli.action == HELP);
  assert(cli_parse({ "--nope" }, &cli) != "");
  assert(cli_parse({ "-x" }, &cli) != "");
  assert(cli_parse({ "--initial" }, &cli).starts_with("unknown option"));
  assert(cli_parse({ "a", "--batch", "b" }, &cli) != "");

  // "--" stays for Lua, and nothing after it is an option.
  assert(cli_parse({ "-", "--", "--clean", "-", "--" }, &cli) == "" && cli.piped && !cli.clean);
  assert(cli_files(&cli) == "- -- --clean - --", "got '%s'", cli_files(&cli));
  assert(cli_parse({ "--", "-" }, &cli) == "" && !cli.piped);
}

// Runs test/lua/cli_options.lua in an editor started with `args`.
fn void check_started(String[] args, String piped = "") @private
{
  sys_reset(true, null);
  defer ts_reset_all();
  ui_open_headless();
  defer ui_close();
  Cli cli;
  String problem = cli_parse(args, &cli);
  assert(problem == "", "%s", problem);
  cli.piped_text = piped;
  LuaRt rt;
  defer rt.close();
  defer proc_shutdown();
  assert(rt.init(cli.files.array_view(), false, &cli));
  assert(rt.run_file("test/lua/cli_options.lua"));
}

fn void test_cli_options_reach_lua() @test => @pool()
{
  check_started({ "--clean" });
  check_started({ "--init", "test/lua/cli_init.lua" });
  check_started({ "+2:3", "-", "--", "-", "--clean", "+5" }, "one\ntwo\xff\r\n\x00three");
  check_started({ "-" }, "");
}
