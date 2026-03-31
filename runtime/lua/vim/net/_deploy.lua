--- Remote Neovim auto-deploy module.
---
--- Downloads and installs Neovim on a remote machine over SSH so that a
--- headless server can be started there.  Designed as a library: errors are
--- returned to the caller, never surfaced via vim.notify().
---
--- @module vim.net._deploy

local M = {}

--- Minimum Neovim version required on the remote for --remote-ui support.
M.MIN_VERSION = '0.11.0'

---------------------------------------------------------------------------
-- Internal helpers
---------------------------------------------------------------------------

--- Execute a command on a remote host via SSH.
--- @param host string  SSH host spec (e.g. "user@hostname")
--- @param cmd  string  Shell command to run remotely
--- @return { code: integer, stdout: string, stderr: string }
local function ssh_exec(host, cmd)
  local obj = vim.system({ 'ssh', host, cmd }, { text = true }):wait()
  return { code = obj.code, stdout = obj.stdout or '', stderr = obj.stderr or '' }
end

--- Semver less-than comparison.  Only compares major.minor.patch.
--- @param a string  e.g. "0.10.3"
--- @param b string  e.g. "0.11.0"
--- @return boolean  true if a < b
local function version_lt(a, b)
  local a1, a2, a3 = a:match('(%d+)%.(%d+)%.(%d+)')
  local b1, b2, b3 = b:match('(%d+)%.(%d+)%.(%d+)')
  if not (a1 and b1) then return false end
  a1, a2, a3 = tonumber(a1), tonumber(a2), tonumber(a3)
  b1, b2, b3 = tonumber(b1), tonumber(b2), tonumber(b3)
  if a1 ~= b1 then return a1 < b1 end
  if a2 ~= b2 then return a2 < b2 end
  return a3 < b3
end

--- Parse the 3-line output of our platform-detection command.
--- Expected input (one SSH call):
---   uname -s
---   uname -m
---   ls /lib/ld-musl* 2>/dev/null && echo MUSL || echo GLIBC
--- @param stdout string
--- @return { os: string, arch: string, libc: string }?
local function parse_detect(stdout)
  local lines = {}
  for line in stdout:gmatch('[^\r\n]+') do
    lines[#lines + 1] = line
  end
  if #lines < 3 then return nil end
  -- The libc detection command is: ls /lib/ld-musl* 2>/dev/null && echo MUSL || echo GLIBC
  -- On musl: ls prints the path(s) then "MUSL" (extra lines).
  -- On glibc: ls fails silently, prints "GLIBC".
  -- So we take the *last* line as the libc indicator.
  return {
    os   = lines[1]:lower(),      -- "linux" | "darwin" | "freebsd"
    arch = lines[2]:lower(),      -- "x86_64" | "aarch64" | …
    libc = lines[#lines]:upper(), -- "MUSL" | "GLIBC"
  }
end

--- Build the download URL and determine the archive format.
--- @param info { os: string, arch: string, libc: string }
--- @param version string  Neovim release tag, e.g. "0.11.0"
--- @return { url: string, format: string }?  nil if unsupported
--- @return string?  error message if unsupported
local function resolve_asset(info, version)
  local base = 'https://github.com/neovim/neovim/releases/download/v' .. version

  if info.os == 'darwin' then
    local arch = info.arch == 'arm64' and 'arm64' or 'x86_64'
    return { url = base .. '/nvim-macos-' .. arch .. '.tar.gz', format = 'tar.gz' }
  end

  if info.os == 'linux' then
    if info.libc == 'MUSL' then
      return nil, 'unsupported platform: musl libc (Neovim does not ship musl-compatible binaries)'
    end
    if info.arch == 'x86_64' then
      return { url = base .. '/nvim-linux-x86_64.tar.gz', format = 'tar.gz' }
    elseif info.arch == 'aarch64' then
      return { url = base .. '/nvim-linux-arm64.tar.gz', format = 'tar.gz' }
    end
  end

  return nil, string.format('unsupported platform: os=%s arch=%s libc=%s', info.os, info.arch, info.libc)
end

--- Check whether nvim-remote is already installed and return its version.
--- @param host string
--- @param nvim_path string
--- @return string?  version string or nil if missing/broken
local function check_nvim(host, nvim_path)
  local r = ssh_exec(host, nvim_path .. ' --version 2>/dev/null || echo MISSING')
  if r.code ~= 0 or r.stdout:find('MISSING') then return nil end
  return r.stdout:match('NVIM v(%d+%.%d+%.%d+)')
end

--- Run the download-and-install compound command on the remote.
--- @param host string
--- @param asset { url: string, format: string }
--- @param install_dir string
--- @param binary_name string
--- @return string?  error message or nil on success
local function install_remote(host, asset, install_dir, binary_name)
  local bin_path = install_dir .. '/' .. binary_name

  local share_dir = install_dir:gsub('/bin$', '') .. '/share/nvim-remote'
  local script = string.format([[set -e
mkdir -p %s %s
TMPF=$(mktemp)
if command -v curl >/dev/null 2>&1; then
  curl -fsSL -o "$TMPF" '%s'
elif command -v wget >/dev/null 2>&1; then
  wget -qO "$TMPF" '%s'
else
  echo "neither curl nor wget found" >&2; exit 1
fi
tar xzf "$TMPF" -C %s --strip-components=1
rm -f "$TMPF"
ln -sf %s/bin/nvim %s
%s --version >/dev/null 2>&1]], install_dir, share_dir, asset.url, asset.url,
    share_dir, share_dir, bin_path, bin_path)

  local r = ssh_exec(host, script)
  if r.code ~= 0 then
    return 'install failed (exit ' .. r.code .. '): ' .. r.stderr
  end
  return nil
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

--- Deploy Neovim on a remote host.
---
--- @param host string  SSH host spec (e.g. "user@hostname")
--- @param opts? { version?: string, install_dir?: string, binary_name?: string, force?: boolean }
--- @param on_done? fun(err?: string, nvim_path?: string)  If nil, runs synchronously.
--- @return string? err, string? nvim_path  (sync mode only)
function M.deploy(host, opts, on_done)
  opts = opts or {}
  local version     = opts.version     or M.MIN_VERSION
  local install_dir = opts.install_dir or '~/.local/bin'
  local binary_name = opts.binary_name or 'nvim-remote'
  local force       = opts.force       or false
  local nvim_path   = install_dir .. '/' .. binary_name

  local function do_deploy()
    -- Step 1: Check existing installation (1 SSH call)
    if not force then
      local cur = check_nvim(host, nvim_path)
      if cur and not version_lt(cur, version) then
        return nil, nvim_path
      end
    end

    -- Step 2: Detect remote platform (1 SSH call)
    local detect_cmd = "uname -s; uname -m; ls /lib/ld-musl* 2>/dev/null && echo MUSL || echo GLIBC"
    local r = ssh_exec(host, detect_cmd)
    if r.code == 255 then
      return 'SSH connection failed: ' .. r.stderr, nil
    end
    if r.code ~= 0 then
      return 'platform detection failed (exit ' .. r.code .. '): ' .. r.stderr, nil
    end

    local info = parse_detect(r.stdout)
    if not info then
      return 'could not parse platform info: ' .. r.stdout, nil
    end

    local asset, err = resolve_asset(info, version)
    if not asset then
      return err, nil
    end

    -- Step 3: Download and install (1 SSH call)
    err = install_remote(host, asset, install_dir, binary_name)
    if err then
      return err, nil
    end

    return nil, nvim_path
  end

  if on_done then
    vim.schedule(function()
      local err, path = do_deploy()
      on_done(err, path)
    end)
  else
    return do_deploy()
  end
end

--- Exposed for unit testing.
M._ = {
  version_lt    = version_lt,
  resolve_asset = resolve_asset,
  parse_detect  = parse_detect,
}

return M
