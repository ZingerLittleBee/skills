local home = assert(os.getenv("HOME"), "HOME is required for the Rex shortcuts.")
local documents = home .. "/Documents"
local worktree_root = documents .. "/worktree"

rex.action{
  name = "new_documents_session",
  title = "New Session in Documents",
  category = "Session",
  run = function(ctx)
    if ctx.server and ctx.server ~= "" then
      rex.client.queue("session.new")
      return
    end

    local session, err = rex.call("session.create", {
      initial_windows = {{
        layout = rex.layout.block{
          flavor = "com.superlogical.terminal.shell",
          options = { cwd = documents },
        },
      }},
    })
    if not session then
      error(err)
    end

    rex.client.queue("session.select", { session_id = session.session_id })
    return session
  end,
}

rex.unbind("cmd+n", "session.new")
rex.bind("cmd+n", "new_documents_session")

local worktree_spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local worktree_commands = {}

local function find_window(window_id)
  local response = rex.call("target.resolve", { kinds = { "window" }, queries = { window_id } })
  local match = response and response.results and response.results[1]
  local window = match and match.target
  if window and window.window_id == window_id then
    return window
  end
end

local function run_with_worktree_progress(argv, options, window_id, title)
  if worktree_commands[window_id] then
    return nil, "A worktree operation is already running in this tab."
  end

  worktree_commands[window_id] = true
  local command, err = rex.exec.start(argv, options)
  if not command then
    worktree_commands[window_id] = nil
    return nil, err
  end

  local original_label, shown_label
  local frame = 1
  local result, wait_err = command:wait(0.3)
  while not result and wait_err == "timeout" do
    local window = find_window(window_id)
    if not window or (shown_label and window.label ~= shown_label) then
      break
    end
    original_label = original_label or window.label
    local next_label = worktree_spinner[frame] .. " " .. title
    if not rex.session.set_window_label{
      session_id = window.session_id, window_id = window_id, label = next_label,
    } then
      break
    end
    shown_label = next_label
    frame = frame % #worktree_spinner + 1
    result, wait_err = command:wait(0.15)
  end
  if not result and wait_err == "timeout" then
    result, wait_err = command:wait()
  end

  if shown_label then
    local window = find_window(window_id)
    if window and window.label == shown_label then
      if original_label == "Window " .. window_id:sub(-8) then
        original_label = ""
      end
      rex.session.set_window_label{
        session_id = window.session_id, window_id = window_id, label = original_label,
      }
    end
  end
  worktree_commands[window_id] = nil
  return result, wait_err
end

local function run_command(argv, timeout, window_id, title)
  local options = { timeout = timeout or 10 }
  local result, err
  if window_id then
    result, err = run_with_worktree_progress(argv, options, window_id, title)
  else
    result, err = rex.exec(argv, options)
  end
  if not result then
    error(err, 2)
  end
  if not result.ok then
    local detail = result.stderr:gsub("%s+$", "")
    error(detail ~= "" and detail or ("Command failed: " .. argv[1]), 2)
  end
  return result.stdout
end

local function terminal_directory(block_id, server, session_id)
  if not block_id then
    return nil
  end
  local target = { block_id = block_id, session_id = session_id }
  local result = server.block.call("com.superlogical.terminal", "pwd", target)
  local path = result and result.pwd and result.pwd:match("^file://[^/]*(/.*)$")
  if path then
    return (path:gsub("%%(%x%x)", function(hex)
      return string.char(tonumber(hex, 16))
    end))
  end

  local process = server.block.call("com.superlogical.terminal", "process", target)
  local foreground = process and process.foreground
  local cwd = foreground and foreground.cwd
  if cwd and cwd:sub(1, 1) == "/" and foreground.name ~= "ssh" and foreground.name ~= "mosh-client" then
    return cwd
  end
end

local function active_terminal_directory(server, session_id)
  local session = server.session.view{ session_id = session_id }
  if not session or not session.windows then
    return nil
  end
  for _, window in ipairs(session.windows) do
    if window.window_id == session.active_window_id then
      return terminal_directory(window.focused_block_id, server, session_id)
    end
  end
end

local function git_directory(directory)
  if directory then
    local result = rex.exec({ "git", "-C", directory, "rev-parse", "--is-inside-work-tree" })
    if result and result.ok and result.stdout == "true\n" then
      return directory
    end
  end
end

local function random_worktree_branch()
  local adjectives = { "brave", "calm", "clear", "green", "lucky", "quiet", "rapid", "silver" }
  local nouns = { "river", "cloud", "field", "forest", "harbor", "meadow", "stone", "valley" }
  local seed = math.random(0, 0xffff)
  local adjective = adjectives[seed % #adjectives + 1]
  local noun = nouns[math.floor(seed / #adjectives) % #nouns + 1]
  return string.format("%s-%s-%04x", adjective, noun, seed)
end

local function suggested_worktree_branch(repo, repo_worktrees)
  local refs = "\n" .. run_command({
    "git", "-C", repo, "for-each-ref", "--format=%(refname)", "refs/heads",
  })

  for _ = 1, 20 do
    local branch = random_worktree_branch()
    local ref = "\nrefs/heads/" .. branch
    if not refs:find(ref .. "\n", 1, true) and not refs:find(ref .. "/", 1, true) then
      local path = repo_worktrees .. "/" .. branch
      local available, err = rex.exec({ "/bin/test", "!", "-e", path, "-a", "!", "-L", path })
      if not available then
        error(err)
      end
      if available.ok then
        return branch
      end
    end
  end

  error("Could not find an available worktree branch name.")
end

local function open_worktree_tab(ctx, branch, options)
  return rex.call("session.new_window", {
    session_id = ctx.session_id,
    window_label = #branch <= 128 and branch or nil,
    focus = true,
    layout = rex.layout.block{
      flavor = "com.superlogical.terminal.shell",
      options = options,
    },
  })
end

local zero_client_id = "client:00000000-0000-0000-0000-000000000000"

local function sleep_seconds(seconds)
  rex.exec({ "/bin/sleep", tostring(seconds) }, { timeout = seconds + 5 })
end

local function is_app_client(ctx, remote)
  if ctx.origin == "key" or ctx.origin == "palette" then
    return true
  end
  if remote or not ctx.client_id then
    return false
  end
  local client = rex.call("client.inspect", { client_id = ctx.client_id })
  return client and client.client and client.client.info and client.client.info.kind == "app"
end

local function terminal_size(server, session_id, block_id)
  if not block_id then
    return nil
  end
  return server.block.call("com.superlogical.terminal", "size", {
    session_id = session_id,
    block_id = block_id,
  })
end

local function terminal_owner(server, session_id, block_id)
  local size = terminal_size(server, session_id, block_id)
  local owner = size and size.owner
  if owner and owner ~= "" and owner ~= zero_client_id then
    return owner
  end
end

local function has_client_size(size, client_id)
  if not size or not size.desired then
    return false
  end
  for _, entry in ipairs(size.desired) do
    if entry.client_id == client_id then
      return true
    end
  end
  return false
end

local function perform_select_window(server, client_id, ctx, window_id, block_id)
  for attempt = 1, 5 do
    sleep_seconds(attempt == 1 and 0.15 or 0.2)
    local res, err = server.call("client.perform", {
      client_id = client_id,
      action = "session.select",
      origin = ctx.origin or "key",
      timeout_ms = 2000,
      args = {
        session_id = ctx.session_id,
        window_id = window_id,
      },
    })
    if not res then
      if err and err:find("refused", 1, true) then
        return false
      end
    elseif not block_id then
      return true
    else
      sleep_seconds(0.1)
      if has_client_size(terminal_size(server, ctx.session_id, block_id), client_id) then
        return true
      end
    end
  end
  return false
end

local function select_worktree_tab(ctx, server, remote, tab)
  if not is_app_client(ctx, remote) then
    return
  end
  local block_id = tab.block_ids and tab.block_ids[1]
  if remote then
    local target_client = terminal_owner(server, ctx.session_id, block_id)
      or terminal_owner(server, ctx.session_id, ctx.block_id)
    if target_client then
      perform_select_window(server, target_client, ctx, tab.window_id, block_id)
    end
    return
  end
  if ctx.client_id and perform_select_window(rex, ctx.client_id, ctx, tab.window_id, block_id) then
    return
  end
  sleep_seconds(0.25)
  rex.client.queue("session.select", {
    session_id = ctx.session_id,
    window_id = tab.window_id,
  })
end

local remote_worktree_command = [=[
set -e
repo=$1
branch=$2
base=$3

case "$repo" in
  '~/'*) repo="$HOME/${repo#\~/}" ;;
esac

git check-ref-format "refs/heads/$branch" || {
  printf '%s\n' 'Enter a valid new Git branch name.' >&2
  exit 1
}
if ! IFS= read -r -d '' main < <(git -C "$repo" worktree list --porcelain -z); then
  printf '%s\n' 'Could not find a Git repository in the focused directory.' >&2
  exit 1
fi
main=${main#worktree }
repo_name=${main##*/}
if [[ -z "$repo_name" ]]; then
  printf '%s\n' 'Git did not report the main worktree.' >&2
  exit 1
fi
repo_worktrees="$HOME/Documents/worktree/$repo_name"
directory="$repo_worktrees/$branch"
commit=$(git -C "$repo" rev-parse --verify --end-of-options "$base^{commit}")
mkdir -p -- "$repo_worktrees"
git -C "$repo" worktree add -b "$branch" -- "$directory" "$commit"
cd -- "$directory"
exec "${SHELL:-/bin/sh}" -l
]=]

rex.action{
  name = "new_worktree_tab",
  title = "New Worktree Tab…",
  category = "Session",
  args = { repo = "string?", branch = "string?", base = "string?" },
  run = function(ctx, args)
    if not ctx.session_id then
      error("Open a Rex session before creating a worktree tab.")
    end

    local remote = ctx.server and ctx.server ~= ""
    local server = remote and rex.server(ctx.server) or rex
    local repo = args.repo
    if not repo and (remote or ctx.block_id) then
      local directory = ctx.block_id and terminal_directory(ctx.block_id, server, ctx.session_id)
        or remote and active_terminal_directory(server, ctx.session_id)
      repo = remote and directory or git_directory(directory)
    end
    if not repo then
      local suggested = not remote and not ctx.block_id
        and git_directory(active_terminal_directory(server, ctx.session_id)) or nil
      repo = rex.ui.input{
        title = "Git repository directory",
        placeholder = "~/Documents/project",
        value = suggested,
        confirm = "Use repository",
      }
      if repo == nil then return end
    end
    if repo:sub(1, 1) ~= "/" and repo:sub(1, 2) ~= "~/" then
      error("Enter an absolute repository directory or a path starting with ~/.")
    end

    local repo_worktrees
    if not remote then
      repo = repo:gsub("^~/", home .. "/")
      local worktrees = run_command({ "git", "-C", repo, "worktree", "list", "--porcelain", "-z" })
      local main_directory = worktrees:match("^worktree ([^%z]+)")
      local repo_name = main_directory and main_directory:match("([^/]+)/*$")
      if not repo_name then
        error("Git did not report the main worktree.")
      end
      repo_worktrees = worktree_root .. "/" .. repo_name
    end

    local branch = args.branch or rex.ui.input{
      title = "New branch",
      value = remote and random_worktree_branch() or suggested_worktree_branch(repo, repo_worktrees),
    }
    if branch == nil then return end
    if branch == "" or branch:sub(1, 1) == "-" then
      error("Enter a new Git branch name.")
    end
    if not remote then
      run_command({ "git", "check-ref-format", "refs/heads/" .. branch })
    end

    local base = args.base or rex.ui.input{
      title = "Start from branch or commit",
      value = "HEAD",
      confirm = "Create worktree",
    }
    if base == nil then return end

    if remote then
      local tab, err = open_worktree_tab(ctx, branch, {
        command = { "bash", "-c", remote_worktree_command, "rex-worktree", repo, branch, base },
        exit = { on_completion = false },
      })
      if not tab then error(err) end
      select_worktree_tab(ctx, server, remote, tab)
      return tab
    end

    local commit = run_command({
      "git", "-C", repo, "rev-parse", "--verify", "--end-of-options", base .. "^{commit}",
    }):gsub("%s+$", "")

    local directory = repo_worktrees .. "/" .. branch
    run_command({ "/bin/mkdir", "-p", repo_worktrees })
    run_command({ "git", "-C", repo, "worktree", "add", "-b", branch, "--", directory, commit }, 120)

    local tab, err = open_worktree_tab(ctx, branch, { cwd = directory })
    if not tab then
      error("Worktree created at " .. directory .. ". Could not open the Rex tab: " .. err)
    end
    select_worktree_tab(ctx, server, remote, tab)
    return tab
  end,
}

rex.bind("ctrl+alt+cmd+n", "new_worktree_tab")

local worktree_removal_source = [=[
local function worktree_window(server, target)
  local placement, err = server.session.describe_block(target)
  if not placement then error(err, 0) end
  local window_id = placement.block.window_id
  if not window_id then
    error("Focus a terminal in a Rex tab before removing its worktree.", 0)
  end
  return window_id
end

local function worktree_target(server, target)
  local terminal = server.block.call("com.superlogical.terminal", "process", target)
  local foreground = terminal and terminal.foreground
  local cwd = foreground and foreground.cwd
  if not cwd or cwd:sub(1, 1) ~= "/" then
    error("Could not determine the focused terminal's working directory.", 0)
  end
  if foreground.name == "ssh" or foreground.name == "mosh-client" then
    error("Focus a terminal on the Rex host in a linked Git worktree.", 0)
  end
  return { cwd = cwd, pid = foreground.pid, window_id = worktree_window(server, target) }
end

local function check_worktree_target(target, expected)
  local current = worktree_target(rex, target)
  if current.window_id ~= expected.window_id or current.cwd ~= expected.cwd or current.pid ~= expected.pid then
    error("The terminal changed tabs, processes, or directories. Run the shortcut again from the worktree.", 0)
  end
end

local function remove_worktree(target, expected, run_command)
  local cwd, window_id = expected.cwd, expected.window_id
  local root = run_command({ "git", "-C", cwd, "rev-parse", "--show-toplevel" }):gsub("\n$", "")
  if cwd ~= root and cwd:sub(1, #root + 1) ~= root .. "/" then
    error("The focused terminal is not inside the detected Git worktree.", 0)
  end

  local worktrees = run_command({ "git", "-C", root, "worktree", "list", "--porcelain", "-z" })
  local _, entry_start = worktrees:find("\0\0worktree " .. root .. "\0", 1, true)
  if not entry_start then
    error("Only linked Git worktrees can be removed. The main checkout is protected.", 0)
  end

  local entry_end = worktrees:find("\0\0", entry_start, true) or #worktrees
  local entry = worktrees:sub(entry_start, entry_end)
  if entry:find("\0detached\0", 1, true) then
    local refs = run_command({
      "git", "-C", root, "for-each-ref", "--count=1", "--contains=HEAD", "--format=%(refname)",
      "refs/heads", "refs/remotes", "refs/tags",
    })
    if refs == "" then
      error("Save the detached HEAD on a branch before removing this worktree.", 0)
    end
  end

  local changes = run_command({
    "git", "-C", root, "status", "--porcelain=v1", "-z", "--untracked-files=normal",
    "--ignored=matching", "--ignore-submodules=none",
  }, 60, window_id, "Checking worktree…")
  if changes ~= "" then
    error("This worktree has modified, untracked, or ignored files. Review them before removing it.", 0)
  end

  check_worktree_target(target, expected)
  run_command({ "git", "-C", root, "worktree", "remove", "--", root }, 120, window_id, "Removing worktree…")

  local placement = rex.session.describe_block(target)
  if not placement or placement.block.window_id ~= window_id then
    error("Worktree removed at " .. root .. ". Its terminal moved or closed, so no tab was closed.", 0)
  end
  local closed, close_err = rex.session.close_window{ session_id = target.session_id, window_id = window_id }
  if not closed then
    error("Worktree removed at " .. root .. ". Could not close its Rex tab: " .. close_err, 0)
  end
  return { removed_worktree = root, closed_window_id = window_id }
end
]=]

local worktree_target, remove_worktree = assert(loadstring(
  worktree_removal_source .. "\nreturn worktree_target, remove_worktree", "=worktree removal"
))()

local remote_worktree_removal_script = worktree_removal_source .. [=[

local function run_git(argv, timeout, _, title)
  if title then print(title) end
  local result, err = rex.exec(argv, { timeout = timeout or 10 })
  if not result then error(err, 0) end
  if not result.ok then
    local detail = result.stderr:gsub("%s+$", "")
    error(detail ~= "" and detail or "Git command failed.", 0)
  end
  return result.stdout
end

local target = { session_id = rex.session_id, block_id = rex.block_id }
check_worktree_target(target, rex.args)
return remove_worktree(target, rex.args, run_git)
]=]

local remote_rex_command = [=[
rex_bin=$(command -v rex) || rex_bin="$HOME/.local/bin/rex"
if [ ! -x "$rex_bin" ]; then
  rex_bin="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
fi
if [ ! -x "$rex_bin" ]; then
  printf '%s\n' 'Could not find the Rex CLI on this host.' >&2
  exit 1
fi
exec "$rex_bin" --autostart=false do -s "$1" -b "$2" -e "$3" --args "$4"
]=]

rex.action{
  name = "remove_current_worktree",
  title = "Remove Current Git Worktree",
  category = "Session",
  run = function(ctx)
    if not ctx.session_id or not ctx.block_id then
      error("Focus a terminal pane in a linked Git worktree.")
    end
    local target = { session_id = ctx.session_id, block_id = ctx.block_id }
    if ctx.server and ctx.server ~= "" then
      local server = rex.server(ctx.server)
      local expected = worktree_target(server, target)
      local tab, err = server.session.new_window{
        session_id = ctx.session_id,
        window_label = "Remove Worktree",
        focus = false,
        layout = rex.layout.block{
          flavor = "com.superlogical.terminal.shell",
          options = {
            command = {
              "/bin/sh", "-c", remote_rex_command, "rex-worktree",
              ctx.session_id, ctx.block_id, remote_worktree_removal_script, assert(rex.json.encode(expected)),
            },
            exit = { quick_exit_threshold_ms = 240000 },
          },
        },
      }
      if not tab then error(err) end
      return tab
    end
    return remove_worktree(target, worktree_target(rex, target), run_command)
  end,
}

rex.bind("ctrl+alt+cmd+x", "remove_current_worktree")
