local n = require('test.functional.testnvim')()
local t = require('test.testutil')
local skip_integ = os.getenv('NVIM_TEST_INTEG') ~= '1'

local exec_lua = n.exec_lua

describe('vim.net._deploy', function()
  before_each(function()
    n:clear()
  end)

  describe('version_lt', function()
    local function vlt(a, b)
      return exec_lua([[
        local deploy = require('vim.net._deploy')
        return deploy._.version_lt(...)
      ]], a, b)
    end

    it('detects minor bump', function()
      t.eq(true, vlt('0.10.3', '0.11.0'))
    end)

    it('returns false for equal versions', function()
      t.eq(false, vlt('0.11.0', '0.11.0'))
    end)

    it('returns false for newer minor', function()
      t.eq(false, vlt('0.12.0', '0.11.0'))
    end)

    it('detects patch bump', function()
      t.eq(true, vlt('0.11.0', '0.11.1'))
    end)

    it('handles minor 9 to 10', function()
      t.eq(true, vlt('0.9.5', '0.10.0'))
    end)

    it('major version wins', function()
      t.eq(false, vlt('1.0.0', '0.99.99'))
    end)

    it('handles bad input a', function()
      t.eq(false, vlt('garbage', '0.11.0'))
    end)

    it('handles bad input b', function()
      t.eq(false, vlt('0.11.0', 'garbage'))
    end)
  end)

  describe('parse_detect', function()
    local function pd(stdout)
      return exec_lua([[
        local deploy = require('vim.net._deploy')
        return deploy._.parse_detect(...)
      ]], stdout)
    end

    it('parses Linux x86_64 glibc', function()
      local info = pd('Linux\nx86_64\nGLIBC\n')
      t.eq('linux', info.os)
      t.eq('x86_64', info.arch)
      t.eq('GLIBC', info.libc)
    end)

    it('parses Linux aarch64 musl (4-line output)', function()
      local info = pd('Linux\naarch64\n/lib/ld-musl-aarch64.so.1\nMUSL\n')
      t.eq('linux', info.os)
      t.eq('aarch64', info.arch)
      t.eq('MUSL', info.libc)
    end)

    it('parses glibc (3-line output)', function()
      local info = pd('Linux\nx86_64\nGLIBC\n')
      t.eq('GLIBC', info.libc)
    end)

    it('parses musl with multiple ld-musl matches (5-line output)', function()
      local info = pd('Linux\nx86_64\n/lib/ld-musl-x86_64.so.1\n/lib/ld-musl-i386.so.1\nMUSL\n')
      t.eq('MUSL', info.libc)
    end)

    it('parses Darwin arm64', function()
      local info = pd('Darwin\narm64\nGLIBC\n')
      t.eq('darwin', info.os)
      t.eq('arm64', info.arch)
    end)

    it('returns nil for too few lines', function()
      local info = pd('too short\n')
      t.eq(nil, info)
    end)
  end)

  describe('resolve_asset', function()
    local function ra(info, version)
      return exec_lua([[
        local deploy = require('vim.net._deploy')
        local a, err = deploy._.resolve_asset(...)
        return { asset = a, err = err }
      ]], info, version)
    end

    it('resolves linux x86_64 glibc', function()
      local r = ra({ os = 'linux', arch = 'x86_64', libc = 'GLIBC' }, '0.11.0')
      t.eq('tar.gz', r.asset.format)
      t.eq(
        'https://github.com/neovim/neovim/releases/download/v0.11.0/nvim-linux-x86_64.tar.gz',
        r.asset.url
      )
    end)

    it('rejects linux x86_64 musl', function()
      local r = ra({ os = 'linux', arch = 'x86_64', libc = 'MUSL' }, '0.11.0')
      t.eq(nil, r.asset)
      assert(r.err:find('musl'), 'error should mention musl')
    end)

    it('resolves linux aarch64 glibc', function()
      local r = ra({ os = 'linux', arch = 'aarch64', libc = 'GLIBC' }, '0.11.0')
      t.eq('tar.gz', r.asset.format)
      t.eq(
        'https://github.com/neovim/neovim/releases/download/v0.11.0/nvim-linux-arm64.tar.gz',
        r.asset.url
      )
    end)

    it('rejects linux aarch64 musl', function()
      local r = ra({ os = 'linux', arch = 'aarch64', libc = 'MUSL' }, '0.11.0')
      t.eq(nil, r.asset)
      assert(r.err:find('musl'), 'error should mention musl')
    end)

    it('resolves darwin arm64', function()
      local r = ra({ os = 'darwin', arch = 'arm64', libc = 'GLIBC' }, '0.11.0')
      t.eq('tar.gz', r.asset.format)
      t.eq(
        'https://github.com/neovim/neovim/releases/download/v0.11.0/nvim-macos-arm64.tar.gz',
        r.asset.url
      )
    end)

    it('resolves darwin x86_64', function()
      local r = ra({ os = 'darwin', arch = 'x86_64', libc = 'GLIBC' }, '0.11.0')
      t.eq(
        'https://github.com/neovim/neovim/releases/download/v0.11.0/nvim-macos-x86_64.tar.gz',
        r.asset.url
      )
    end)

    it('rejects freebsd', function()
      local r = ra({ os = 'freebsd', arch = 'x86_64', libc = 'GLIBC' }, '0.11.0')
      t.eq(nil, r.asset)
      assert(r.err ~= nil, 'freebsd should return error message')
    end)
  end)

  describe('integration', function()
    it('deploys to Ubuntu container', function()
      t.skip(skip_integ, 'NVIM_TEST_INTEG not set: skipping deploy integration test')
      local result = exec_lua([[
        local deploy = require('vim.net._deploy')
        local err, path = deploy.deploy('root@localhost -p 2222 -i test/docker/test_key -o StrictHostKeyChecking=no', {
          version = deploy.MIN_VERSION,
          force = true,
        })
        return { err = err, path = path }
      ]])
      t.eq(nil, result.err)
      assert(result.path and result.path:find('nvim%-remote'), 'expected nvim-remote in path')
    end)

    it('detects musl on Alpine container', function()
      t.skip(skip_integ, 'NVIM_TEST_INTEG not set: skipping deploy integration test')
      local result = exec_lua([[
        local deploy = require('vim.net._deploy')
        local err, path = deploy.deploy('root@localhost -p 2223 -i test/docker/test_key -o StrictHostKeyChecking=no', {
          version = deploy.MIN_VERSION,
          force = true,
        })
        return { err = err, path = path }
      ]])
      assert(result.err and result.err:find('musl'), 'expected musl error on Alpine')
      t.eq(nil, result.path)
    end)
  end)
end)
