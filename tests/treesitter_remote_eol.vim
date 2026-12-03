vim9script

# Real SimpleRemote JSON bridge, bundled shell agent and real Tree-sitter
# daemon. Only the ssh transport is replaced by the local suite fixture.
set nomore

const REPO = $SIMPLEREMOTE_TEST_ROOT
const TS = $SIMPLETREESITTER_TEST_ROOT
const TARGET = $SIMPLEREMOTE_TEST_TARGET
const BASE = tempname()
const WIRE_IN = BASE .. '/parser-in.jsonl'
const WIRE_OUT = BASE .. '/parser-out.jsonl'
const WRAPPER = BASE .. '/parser-wrapper'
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
g:simpletreesitter_daemon_path = WRAPPER
g:simpletreesitter_auto_enable_filetypes = ['rust']
g:simpletreesitter_auto_stop = 0
g:simpletreesitter_debounce = 20
writefile(['#!/bin/sh', 'tee ' .. shellescape(WIRE_IN) .. ' | '
  .. shellescape(TS .. '/target/debug/ts-hl-daemon') .. ' "$@" | tee '
  .. shellescape(WIRE_OUT)], WRAPPER)
setfperm(WRAPPER, 'rwx------')
execute 'set runtimepath^=' .. fnameescape(REPO)
execute 'set runtimepath^=' .. fnameescape(TS)
filetype plugin indent on
syntax enable
runtime plugin/simpleremote.vim
runtime plugin/simpletreesitter.vim

def Require(Condition: func(): bool, context: string)
  const deadline = reltime()
  while reltimefloat(reltime(deadline)) < 8.0
    if Condition()
      return
    endif
    sleep 10m
  endwhile
  if !Condition()
    throw context
  endif
enddef

def Messages(file: string): list<dict<any>>
  var rows: list<dict<any>> = []
  if !filereadable(file)
    return rows
  endif
  # The final line can still be in flight while tee writes the trace.
  var lines = readfile(file, 'b')
  if !empty(lines)
    remove(lines, -1)
  endif
  for raw in lines
    add(rows, json_decode(raw))
  endfor
  return rows
enddef

def Requests(buf: number, kind: string): list<dict<any>>
  return filter(Messages(WIRE_IN), (_, row) =>
    get(row, 'buf', -1) == buf && get(row, 'type', '') ==# kind)
enddef

def Ack(buf: number, op: string, revision: number): bool
  return !empty(filter(Messages(WIRE_OUT), (_, row) =>
    get(row, 'buf', -1) == buf && get(row, 'type', '') ==# 'ok'
    && get(row, 'op', '') ==# op && get(row, 'revision', -1) == revision))
enddef

def AssertSnapshot(buf: number, expected: string, eol: bool)
  Require(() => !empty(Requests(buf, 'set_text')), 'parser received no full snapshot')
  var request = Requests(buf, 'set_text')[-1]
  assert_equal(expected, request.text, 'parser received different text bytes')
  assert_equal(eol, get(request, 'eol', 'missing'), 'incorrect final newline metadata')
  Require(() => Ack(buf, 'set_text', request.revision), 'parser did not acknowledge snapshot')
enddef

def Open(path: string, tail: string): number
  g:VimrcRemoteOpen(path)
  Require(() => empty(get(b:, 'vimrc_remote_read', {}))
    && get(get(b:, 'vimrc_remote', {}), 'path', '') ==# path
    && getline('$') ==# tail, 'remote buffer never loaded: ' .. path)
  assert_equal('json', get(g:simpleremote_workspace, 'protocol', ''))
  assert_equal('acwrite', &buftype)
  assert_equal('rust', &filetype)
  return bufnr()
enddef

def Exercise(eol: bool)
  const name = eol ? 'normal.rs' : 'no-eol.rs'
  const path = BASE .. '/' .. name
  const first = 'fn keep() {}'
  const old_tail = 'fn old_tail() {}'
  const new_tail = 'fn new_tail() {}'
  const ending = eol ? "\n" : ''
  const original = first .. "\n" .. old_tail .. ending
  const edited = first .. "\n" .. new_tail .. ending
  writefile(list2blob(str2list(original)), path)
  var buf = Open(path, old_tail)
  assert_equal(eol, &endofline ? true : false)
  AssertSnapshot(buf, original, eol)

  if !eol
    setlocal nofixendofline
  else
    setlocal fixendofline
  endif
  setline(2, new_tail)
  listener_flush(buf)
  # Scripted silent-ex editing does not dispatch TextChanged itself.
  doautocmd <nomodeline> TextChanged
  Require(() => !empty(Requests(buf, 'edit_lines')), 'tail edit did not use a line splice')
  var edit = Requests(buf, 'edit_lines')[-1]
  assert_equal(eol, get(edit, 'eol', 'missing'))
  assert_equal([new_tail], edit.lines)
  assert_equal(2, edit.lstart)
  assert_equal(3, edit.old_lend)
  assert_equal(2, edit.line_count)
  Require(() => Ack(buf, 'edit_lines', edit.revision), 'parser did not acknowledge tail splice')

  write
  Require(() => !&modified && readblob(path) == list2blob(str2list(edited)),
    'the remote save did not preserve the exact final bytes: ' .. name)
  assert_equal(1, len(Requests(buf, 'set_text')), 'tail edit caused an unnecessary full resend')
  bwipeout
  var reopened = Open(path, new_tail)
  assert_notequal(buf, reopened)
  assert_equal(eol, &endofline ? true : false, 'reopened buffer lost EOF state')
  AssertSnapshot(reopened, edited, eol)

  # Only the option changes: changedtick is unchanged, but the parser must
  # still receive the new bytes and acknowledge a distinct snapshot revision.
  var prior = Requests(reopened, 'set_text')[-1]
  var tick = b:changedtick
  setlocal nofixendofline
  if eol
    setlocal noendofline
  else
    setlocal endofline
  endif
  doautocmd <nomodeline> OptionSet endofline
  assert_equal(tick, b:changedtick)
  Require(() => len(Requests(reopened, 'set_text')) > 1,
    'changing only EOF did not resynchronize the parser: ' .. name)
  var switched = first .. "\n" .. new_tail .. (eol ? '' : "\n")
  assert_notequal(prior.revision, Requests(reopened, 'set_text')[-1].revision)
  AssertSnapshot(reopened, switched, !eol)
  write
  Require(() => !&modified && readblob(path) == list2blob(str2list(switched)),
    'the EOF-only save did not land: ' .. name)
  bwipeout
enddef

try
  assert_true(executable(REPO .. '/target/debug/simpleremote-daemon'))
  assert_true(executable(TS .. '/target/debug/ts-hl-daemon'))
  execute 'SimpleRemoteConnect ssh ' .. TARGET .. ' ' .. fnameescape(BASE)
  Require(() => get(g:, 'simpleremote_status', '') ==# 'ssh:' .. TARGET, 'fixture never connected')
  Exercise(false)
  Exercise(true)
catch
  add(v:errors, v:exception .. ' @ ' .. v:throwpoint)
finally
  silent! SimpleRemoteDisconnect
  silent! TsHlDisable
  delete(BASE, 'rf')
endtry
if !empty(v:errors)
  writefile(v:errors, '/dev/stderr')
  cquit
endif
writefile(['SimpleRemote + SimpleTreesitter: exact EOF, parser ACK, incremental edit, save, reopen and EOF-only changes passed'], '/dev/stderr')
qall!
