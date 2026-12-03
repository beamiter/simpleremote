vim9script

# Real Vim, SimpleRemote daemon and bundled remote agent. Only SSH transport
# is swapped for the suite's local fixture.
set nomore
const REPO = $SIMPLEREMOTE_TEST_ROOT
const EC = $SIMPLEEDITORCONFIG_TEST_ROOT
const TARGET = $SIMPLEREMOTE_TEST_TARGET
const BASE = tempname()
mkdir(BASE, 'p', 0o700)
mkdir(BASE .. '/run', '', 0o700)
$XDG_RUNTIME_DIR = BASE .. '/run'
$XDG_CONFIG_HOME = BASE .. '/config'
$XDG_STATE_HOME = BASE .. '/state'
$XDG_CACHE_HOME = BASE .. '/cache'
g:simpleremote_use_daemon = 1
g:simpleremote_state_dir = BASE .. '/state/simpleremote'
g:simpleremote_daemon_path = REPO .. '/target/debug/simpleremote-daemon'
g:simpleremote_agent = BASE .. '/remote-agent'
g:simpleremote_use_sshfs = 'never'
g:simpleremote_workspace_mode = 'virtual'
g:simpleremote_open_tree_on_connect = 0
g:simpleremote_change_directory = 'none'
execute 'set runtimepath^=' .. fnameescape(REPO)
execute 'set runtimepath^=' .. fnameescape(EC)
runtime plugin/simpleremote.vim
runtime plugin/simpleeditorconfig.vim

def Require(Condition: func(): bool, message: string)
  var start = reltime()
  while !Condition() && reltimefloat(reltime(start)) < 8.0
    sleep 10m
  endwhile
  if !Condition()
    throw message
  endif
enddef

def Open(path: string, indent: string)
  g:VimrcRemoteOpen(path)
  Require(() => empty(get(b:, 'vimrc_remote_read', {}))
      && get(get(b:, 'vimrc_remote', {}), 'path', '') ==# path
      && get(get(b:, 'simpleeditorconfig', {}), 'indent_size', '') ==# indent,
    'file or its EditorConfig settings did not load: ' .. path)
enddef

def Save(path: string, expected: blob, case_name: string)
  write
  Require(() => index(['success', 'error', 'stale'],
    get(g:SimpleRemoteWriteState(), 'status', '')) >= 0, 'write was not acknowledged')
  assert_equal('success', get(g:SimpleRemoteWriteState(), 'status', ''), case_name)
  assert_equal(expected, readblob(path), case_name)
enddef

def Run()
  writefile(['root = true', '[*]', 'indent_size = 2',
    '[bom.txt]', 'charset = utf-8-bom',
    '[crlf.txt]', 'end_of_line = crlf',
    '[combined.txt]', 'charset = utf-8-bom', 'end_of_line = crlf', 'insert_final_newline = false',
    '[bin.txt]', 'charset = utf-8-bom', 'end_of_line = crlf',
    '[invalid.txt]', 'charset = utf-8-bom', 'end_of_line = crlf',
    '[empty.txt]', 'charset = utf-8-bom', 'insert_final_newline = true',
    '[to-lf.txt]', 'charset = utf-8', 'end_of_line = lf', 'insert_final_newline = false',
    '[mixed.txt]', 'end_of_line = crlf'], BASE .. '/.editorconfig')
  # UTF-8 云图 + ascii "tail" with ordinary LF.
  var src = 0zE4BA91E59BBE0A7461696C0A
  var cases = [
    ['bom.txt', src, 0zEFBBBFE4BA91E59BBE0A7461696C0A],
    ['crlf.txt', src, 0zE4BA91E59BBE0D0A7461696C0D0A],
    ['combined.txt', src, 0zEFBBBFE4BA91E59BBE0D0A7461696C],
    ['plain.txt', src, src],
    ['bin.txt', 0z4100420A, 0z4100420A],
    ['invalid.txt', 0zFF410A, 0zFF410A],
    ['empty.txt', 0z, 0zEFBBBF],
    ['to-lf.txt', 0zEFBBBF410D0A420D0A, 0z410A42],
    ['mixed.txt', 0z410D0A420A, 0z410D0A420A],
  ]
  for [name, input, _] in cases
    writefile(input, BASE .. '/' .. name)
  endfor
  execute 'SimpleRemoteConnect ssh ' .. TARGET .. ' ' .. fnameescape(BASE)
  Require(() => get(g:, 'simpleremote_status', '') ==# 'ssh:' .. TARGET,
    'local SSH fixture did not connect')
  for [name, _, expected] in cases
    var path = BASE .. '/' .. name
    Open(path, '2')
    Save(path, expected, name .. ': first write')
    bwipeout
    Open(path, '2')
    Save(path, expected, name .. ': repeated save after reread')
    if name ==# 'crlf.txt'
      setline(2, 'edited')
      Save(path, 0zE4BA91E59BBE0D0A6564697465640D0A, 'edit bare line after CRLF reread')
    endif
    bwipeout
  endfor

  # A successful disk write must not claim the now-different in-memory
  # format was saved if a write-post hook changes it without editing text.
  var bom_path = BASE .. '/bom.txt'
  Open(bom_path, '2')
  var tick = b:changedtick
  autocmd BufWritePost <buffer> setlocal nobomb
  write
  Require(() => get(g:SimpleRemoteWriteState(), 'status', '') !=# 'pending',
    'format-changing write-post was not acknowledged')
  assert_equal('stale', get(g:SimpleRemoteWriteState(), 'status', ''))
  assert_equal(tick, b:changedtick)
  assert_true(&modified)
  assert_equal(0zEFBBBFE4BA91E59BBE0A7461696C0A, readblob(bom_path))
  bwipeout!

  # The encoder failing must not turn nonempty edited text into a successful
  # empty remote save. The remote agent was already spawned with its own PATH.
  var path = BASE .. '/plain.txt'
  Open(path, '2')
  setline(1, 'changed')
  var saved_path = $PATH
  var stub = BASE .. '/base64'
  writefile(['#!/bin/sh', 'exit 23'], stub)
  setfperm(stub, 'rwx------')
  try
    $PATH = BASE .. ':' .. saved_path
    silent write
    assert_equal('error', get(g:SimpleRemoteWriteState(), 'status', ''))
    assert_match('cannot encode remote save', get(g:SimpleRemoteWriteState(), 'message', ''))
    assert_true(&modified)
    assert_equal(src, readblob(path), 'encoder failure changed remote bytes')
  finally
    $PATH = saved_path
  endtry
enddef

try
  Run()
catch
  add(v:errors, v:exception .. ' @ ' .. v:throwpoint)
finally
  silent! SimpleRemoteDisconnect
  delete(BASE, 'rf')
endtry
if !empty(v:errors)
  writefile(v:errors, '/dev/stderr')
  cquit
endif
writefile(['SimpleRemote + SimpleEditorConfig: byte-exact first and repeated saves passed'], '/dev/stderr')
qall!
