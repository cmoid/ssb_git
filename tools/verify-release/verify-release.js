// SPDX-License-Identifier: GPL-2.0-only
//
// Copyright (C) 2026 Commonwealth of Scuttlebutt
//
// Check release downloads without an SSB node.
//
//   node verify-release.js [--author @<key>.ed25519] RELEASE.json [FILE...]
//
// RELEASE.json holds a release's messages as signed — what
// `git ssb release show <tag> --print json` prints, and what erlbutt's
// `make release` attaches to its GitHub releases as <product>-<tag>.release.json:
// a JSON array of {"key", "value"}, the git-release first, then the
// git-release-asset and git-release-edit messages that count for it.  (A
// single {"key", "value"} object, a bare git-release, is accepted too.)
// Each FILE is a downloaded asset of that release.
//
// It checks:
//   1. every message: its signature, and that it hashes to its id;
//   2. that every message is by the release's author and names the
//      release — only those count (doc/ssb-git.texi, "Whose Word Counts");
//   3. that the author is the key given with --author;
//   4. each FILE: the release names it, as its current asset of that name,
//      with that length and sha256.
// It also says whether the release is withdrawn, and why.
//
// Without --author, 3 is not checked, and that proves little: anyone can
// sign a release.json of their own.  The author's key is what to compare
// against, from a source you trust — the feed you follow, or the footer
// of a release you already trust.
//
// Exit status: 0 when every check passes, 1 when any fails, 2 on bad usage.
// A withdrawn release is reported, not failed.
//
// No dependencies: Node's crypto does ed25519 (Node 12 and later).

'use strict'

var fs = require('fs')
var crypto = require('crypto')
var path = require('path')

function usage () {
  console.error('usage: node verify-release.js [--author @<key>.ed25519] RELEASE.json [FILE...]')
  process.exit(2)
}

var args = process.argv.slice(2)
var trusted = null
if (args[0] === '--author') {
  if (args.length < 2) usage()
  trusted = args[1]
  args = args.slice(2)
}
if (args.length < 1) usage()
var file = args[0]
var files = args.slice(1)

var failed = false
function check (ok, what) {
  console.log((ok ? 'ok      ' : 'FAILED  ') + what)
  if (!ok) failed = true
}

var msgs
try {
  msgs = JSON.parse(fs.readFileSync(file, 'utf8'))
} catch (e) {
  console.error(file + ': ' + e.message)
  process.exit(1)
}
if (!Array.isArray(msgs)) msgs = [msgs]
var release = msgs[0]
if (!release || !release.value || !release.value.content ||
    release.value.content.type !== 'git-release') {
  console.error(file + ': does not start with a git-release message ({"key", "value"})')
  process.exit(1)
}
var author = release.value.author

// SSB signs a value without its signature, as JSON.stringify(v, null, 2)
// in the value's own key order, in UTF-8.  A message id is the sha256 of
// the whole value as the same JSON, each character taken as one byte
// (latin1), as ssb-keys has always computed it.
function signatureOk (value) {
  var unsigned = {}
  Object.keys(value).forEach(function (k) {
    if (k !== 'signature') unsigned[k] = value[k]
  })
  try {
    var pub = Buffer.from(String(value.author).replace(/^@/, '').replace(/\.ed25519$/, ''), 'base64')
    var sig = Buffer.from(String(value.signature).replace(/\.sig\.ed25519$/, ''), 'base64')
    var spki = Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pub])
    var key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' })
    return crypto.verify(null, Buffer.from(JSON.stringify(unsigned, null, 2), 'utf8'), key, sig)
  } catch (e) {
    return false
  }
}

function idOf (value) {
  return '%' + crypto.createHash('sha256')
    .update(JSON.stringify(value, null, 2), 'latin1').digest('base64') + '.sha256'
}

msgs.forEach(function (m, i) {
  var v = m && m.value
  var what = (v && v.content && v.content.type) + ' ' + (m && m.key)
  if (!v) { check(false, 'message ' + i + ' has no value'); return }
  check(signatureOk(v) && idOf(v) === m.key, what + ' (seq ' + v.sequence + ')')
  if (i > 0) {
    var c = v.content || {}
    var counts = v.author === author && c.release === release.key &&
      (c.type === 'git-release-asset' || c.type === 'git-release-edit')
    check(counts, '  by the release author, for this release')
  }
})

if (trusted) {
  check(trusted === author, 'the author is ' + trusted)
} else {
  console.log('NOTE    no --author given: anyone can sign a release; compare ' +
              author + ' with the key you trust')
}

// The release's state, as ssb_git_releases folds it: the latest asset of
// each name and the latest withdrawn flag win, by sequence.
var ordered = msgs.slice().sort(function (a, b) { return a.value.sequence - b.value.sequence })
var current = {}
var withdrawn = false
var reason = null
ordered.forEach(function (m) {
  var c = m.value.content
  if (m.value.author !== author) return
  if (m !== release && c.release !== release.key) return
  // within one message the first of a name stands; a later message replaces it
  var seen = {}
  ;(c.assets || []).forEach(function (a) {
    if (seen[a.name]) return
    seen[a.name] = true
    current[a.name] = a
  })
  if (c.type === 'git-release-edit' && typeof c.withdrawn === 'boolean') {
    withdrawn = c.withdrawn
    reason = c.withdrawn && typeof c.reason === 'string' ? c.reason : null
  }
})

var rc = release.value.content
console.log('        release ' + rc.tag + ' of ' + rc.repo + ', commit ' + rc.commit_sha1)
if (withdrawn) console.log('WITHDRAWN ' + (reason || '(no reason given)'))

files.forEach(function (f) {
  var name = path.basename(f)
  var meta = current[name]
  if (!meta) {
    check(false, name + ': not an asset of this release')
    return
  }
  var bytes = fs.readFileSync(f)
  var hex = crypto.createHash('sha256').update(bytes).digest('hex')
  check(bytes.length === meta.length && hex === String(meta.sha256).toLowerCase(),
        name + ': ' + bytes.length + ' bytes, sha256 ' + hex)
})

process.exit(failed ? 1 : 0)
