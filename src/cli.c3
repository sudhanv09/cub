module cub;
import std;
import libc;

// The options of a normal start. Files and their positions are parsed in lua/init.lua, which
// also gets "--" (what follows it is a file, whatever it looks like) and "-" (piped text).
struct Cli
{
  CliAction action;
  bool clean; // --clean: without the user's init.lua and themes
  bool piped; // "-" is among the files
  String init; // --init FILE, empty when not given
  char[] piped_text;
  List{String} files; // what is left for Lua
}

enum CliAction
{
  OPEN,
  HELP,
  VERSION,
}

const String PROJECT_JSON @private = $embed("../project.json");

const String CLI_USAGE = `usage: cub [options] [files or folders]

  FILE:LINE[:COL]     open FILE at a position
  +LINE[:COL] FILE    the same
  -                   open the text piped into cub
  --                  everything after this is a file

  --clean             start without your init.lua and themes
  --init FILE         use FILE instead of ~/.config/cub/init.lua
  --version           print the version
  -h, --help          print this

  --batch SCRIPT [ARGS]   run a Lua script without a window
`;

// The version in project.json, the only place that has it.
fn String cli_version()
{
  String key = `"version": "`;
  String rest = PROJECT_JSON[PROJECT_JSON.index_of(key)!! + key.len..];
  return rest[:rest.index_of(`"`)!!];
}

// Fills `cli` from the arguments after the program's name. Returns what is wrong with them,
// "" when nothing is. The strings are temporary or belong to `args`.
fn String cli_parse(String[] args, Cli* cli)
{
  *cli = {};
  cli.files.tinit();
  for (sz i = 0; i < args.len; i++)
  {
    String arg = args[i];
    if (arg == "--")
    {
      foreach (file : args[i..]) cli.files.push(file);
      break;
    }
    if (arg == "-") cli.piped = true;
    if (arg == "-" || !arg.starts_with("-"))
    {
      cli.files.push(arg);
      continue;
    }
    switch
    {
      case arg == "--help" || arg == "-h":
        cli.action = HELP;
        return "";
      case arg == "--version":
        cli.action = VERSION;
        return "";
      case arg == "--clean":
        cli.clean = true;
      case arg == "--init" || arg.starts_with("--init="):
        if (arg.len > 6)
        {
          cli.init = arg[7..];
        }
        else if (i + 1 < args.len)
        {
          cli.init = args[++i];
        }
        if (cli.init.len == 0) return "--init needs a file";
      case arg == "--batch" || arg == "--screen":
        return string::tformat("%s must be the first argument", arg);
      default:
        return string::tformat("unknown option %s (for a file of that name: cub -- %s)", arg, arg);
    }
  }
  if (cli.clean && cli.init.len > 0) return "--clean and --init exclude each other";
  return "";
}

// cub [args...]: what needs no window is done before there is one.
fn int cli_run(String[] args) => @pool()
{
  Cli cli;
  String problem = cli_parse(args, &cli);
  if (problem.len > 0)
  {
    io::eprintfn("cub: %s\nTry cub --help", problem);
    return 2;
  }
  switch (cli.action)
  {
    case HELP:
      io::print(CLI_USAGE);
      return 0;
    case VERSION:
      io::printfn("cub %s", cli_version());
      return 0;
    case OPEN:
      break;
  }
  if (cli.init.len > 0 && !file::is_file(cli.init))
  {
    io::eprintfn("cub: --init: no file %s", cli.init);
    return 1;
  }
  if (cli.piped)
  {
    if (libc::isatty(libc::STDIN_FD))
    {
      io::eprintfn("cub: - opens piped text, and nothing is piped into cub");
      return 2;
    }
    char[]? text = io::read_fully(mem, io::stdin());
    if (catch err = text)
    {
      io::eprintfn("cub: cannot read the piped text: %s", err);
      return 1;
    }
    cli.piped_text = text;
  }
  defer mem::free(cli.piped_text.ptr);
  return run_window(cli.files.array_view(), &cli);
}
