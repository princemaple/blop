# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.0] - 2027-01-01

### Added

- `Blop.Watcher` watches a mailbox with IDLE on its own connection, sends a message to a process
  when it changes, and connects again when the connection is lost.
- `Client.subscribe/2`, `Client.unsubscribe/2` and `Client.list_subscribed/3` manage the list of
  subscribed mailboxes that the server keeps for the account.
- `Client.idle/2` takes the longest time to wait for an update.

### Changed

- **Breaking:** an `EXPUNGE` update is returned as `{"EXPUNGE", sequence}`, like
  `{"EXISTS", count}`. It used to be returned raw and printed.
- **Breaking:** the day in `:internal_date` is a string such as `"17"`. It used to be a list,
  `["1", "7"]`.
- **Breaking:** `Client.new/1` raises `ArgumentError` for a missing `:host` or a malformed
  `:login`. The `KeyError` and `CaseClauseError` it used to raise showed the password.
- Messages are read much faster: 5 MB took over 2 seconds and now takes a few milliseconds, not
  counting the decoding of the message. Blop also compiles in less than half the time.
- Blop needs `abnf_parsec` 2.2. The reason in a `:parse_error` says which part of the reply was
  expected, and the rest starts where reading failed. It used to start further back.

### Fixed

- A message with a header that cannot be read, such as `Date: garbage`, no longer raises and loses
  all the other messages of the fetch. Only that header is left out. When it is in a part of a
  multipart message, the body is returned in one piece.
- Status texts, quoted strings and mailbox names outside ASCII are accepted and returned as the
  server sent them. Such a reply used to be a `:parse_error`, which also made a successful login
  fail.
- An update that the server sends right after a reply is returned with the next command. It used to
  raise when both arrived in the same read, or was dropped after a rejected APPEND or IDLE.
- Replies to `BODY[HEADER.FIELDS (...)]` are read, as are an `INTERNALDATE` on the first nine days
  of a month and a `BODYSTRUCTURE` next to other items. All of these were a `:parse_error`.
- A quoted string with a quote or a backslash in it, such as the subject `Re: "hello"` in an
  `ENVELOPE`, no longer raises.
- A `FETCH` reply or update with a `UID` no longer raises. The UID is returned as
  `{:uid, number}`.
- Content that is `NIL`, a quoted string or a piece (`BODY[]<0>`) no longer raises, nor do
  `RFC822.TEXT`, item names in lower case and items Blop does not know.
- A command that the server refuses returns `{:error, {"NO" | "BAD", text}}` even when another part
  of the reply cannot be read.
- The reply to `LSUB` is returned as mailboxes, like the one to `LIST`. It used to be returned raw
  and printed as unmatched.

## [0.5.0] - 2027-01-01

### Changed

- **Breaking:** `:timeout` now covers a whole command instead of each read, and the connection and
  greeting together. A server that sends a few bytes at a time can no longer keep a command waiting
  forever. A reply that keeps arriving at 8 KB/s or more may take longer, so large downloads are
  not cut off. APPEND gets a fresh timeout once the message is sent, and IDLE still waits
  indefinitely for updates. If you fetch over slow connections, you may need a higher `:timeout`.
- **Breaking:** `send/2` of a custom `:socket_module` must return `:ok` or `{:error, reason}`. The
  result used to be ignored.
- After a receive error, a send error or an unexpected reply to APPEND or IDLE, the client closes
  the socket and further commands return `{:error, :closed}`, even if the socket module does not
  implement `close/1`. This keeps a late reply from reaching the next command.

### Fixed

- APPEND and IDLE accept untagged responses, including literals, before the continuation or the
  rejection, and updates that follow a rejection.
- Status text that ends in `{n}` is no longer read as the start of a literal.
- IDLE no longer sends `DONE` when the server has already ended it.

## [0.4.3] - 2026-12-21

### Changed

- A failure that is returned to the caller as `{:error, reason}` is no longer also written to the
  log at error level: a rejected login (`new/1` with `:login`, `login/3`), a failed connection or
  greeting, and an unexpected reply to `append/5` or `idle/1`. An application that reports error
  logs, for example to Sentry, no longer gets an event for every wrong password. The raw
  replies are still in the debug log.

## [0.4.2] - 2026-12-21

### Fixed

- A range with a step other than 1 or -1, such as `1..10//2`, was sent as `1:10`, which selects
  every message in between. It is now expanded to `1,3,5,7,9`. The unreachable clause that was meant
  to do this also no longer triggers a compiler warning.
- A range that selects nothing, such as `5..1//2` or `1..5//-1`, used to be sent as `5:1` or `1:5`,
  which IMAP reads as messages 1 to 5, or as an empty string. `Request.sequence_set/1` now leaves
  empty ranges out of a list and raises `ArgumentError` when nothing is left.

## [0.4.1] - 2026-12-21

### Fixed

- Compiling Blop no longer prints "clauses with the same name and arity should be grouped
  together" for `Blop.Structure.build/3`.

## [0.4.0] - 2026-12-21

### Added

- `Client.fetch_structure/2` returns the MIME tree of a message (`BODYSTRUCTURE`) as parsed by the new
  `Blop.Structure`, including RFC 3501 section numbers. Nested multipart structures, which the
  ABNF grammar could not parse, work.
- `Client.fetch_section/3` downloads one part with `BODY.PEEK[section]` as raw bytes, and
  `Blop.Structure.decode/2` decodes them using the part's transfer encoding.
- `Blop.Structure.flatten/1` lists the leaf parts of a structure.

### Fixed

- Fetching `BODY[TEXT]` or a numbered part with `Client.exec/2` no longer raises. The reply is
  `{:body_section, section, bytes}` instead of a parsed message, and `Client.fetch/3` skips it.
- A message part (or any literal) that contains a line starting with the command's tag, such as
  `EX7 OK`, no longer ends the reply early. The tagged line is only looked for outside `{n}`
  literals, so the rest of the data no longer leaks into the next command's reply.
- `Structure.decode/2` returns `7bit`, `8bit` and `binary` bytes unchanged; the `Mail` decoder
  dropped the line break after 998 bytes.
- `Structure.parse/1` returns `{:error, :bad_structure}` for a multipart without a subtype instead
  of raising.
- `fetch_structure/2` and `fetch_section/3` read the FETCH reply as an s-expression: other
  attributes (`FLAGS`, `UID`, `INTERNALDATE`) may come first, the section value may be a quoted
  string, and the keywords are case-insensitive. Message and part numbers must be at least 1.

## [0.3.2] - 2026-12-21

### Fixed

- Fetching a message whose header contains bytes that are not UTF-8 (for example an unencoded GBK
  `Subject:`) raised in `Mail.Parsers.RFC2822` since 0.3.1. The header bytes are now returned as
  Latin-1 read as UTF-8, as before 0.3.1, and can be recovered with
  `:unicode.characters_to_binary(string, :utf8, :latin1)`. The body keeps its original bytes.

## [0.3.1] - 2026-12-21

### Fixed

- Literals containing bytes above 127 (e.g. UTF-8 message bodies sent as 8bit) were re-encoded
  byte by byte and came back garbled; they are now returned unchanged.
- A reply the grammar cannot parse (e.g. a server error text with non-ASCII characters) now
  returns `{:error, {:parse_error, reason, rest}}` instead of raising from `Response.extract/1`.

## [0.3.0] - 2026-12-21

### Added

- `:timeout` option for `Client.new/1` (default 30 seconds) covering connect, greeting and every reply

### Changed

- A timeout or a closed connection now returns `{:error, reason}` and closes the socket, instead of
  raising a `MatchError` or waiting forever. IDLE still waits without a limit for server updates.
- `Client.new/1` returns `{:error, reason}` when connecting, the greeting or the automatic login
  fails. Before, a rejected login still returned `{:ok, client}` with `logged_in: false`.
- Replies are collected as iodata and only the unfinished last line is rescanned for the tagged
  line, so large messages no longer cost quadratic time. A tagged line split across two reads is now
  recognised.
- `Client.list/3` keeps the previous mailbox list when the command fails.
- The debug log no longer contains the password of a `LOGIN` command.

## [0.2.0] - 2025-12-28

### Added

- IMAP IDLE command support for real-time mailbox updates
  - `Client.idle/1` function to enter IDLE state and wait for server notifications
- IMAP CREATE command support for creating new mailboxes
  - `Client.create/2` function to create mailboxes
- IMAP APPEND command support for adding messages to mailboxes
  - `Client.append/4` and `Client.append/5` functions with support for flags and datetime
- Comprehensive integration testing with GreenMail
  - Docker Compose setup for local testing
  - Full lifecycle integration tests
  - IDLE with concurrent append tests
- GitHub Actions CI/CD pipeline
  - Unit tests workflow
  - Integration tests workflow with GreenMail
- Environment-specific configuration files (`config/dev.exs`, `config/test.exs`)

### Changed

- Optimized message receiving logic by replacing regex with efficient binary pattern matching
  - Improved performance of `assemble_msg/2` function
  - Better handling of tagged responses and trailing data
- Updated CI to use Elixir 1.19 and OTP 28
- Improved README with better structure and examples

### Fixed

- Integration test stability improvements
- Unused variable warnings in tests
- Mock socket implementation improvements

## [0.1.5] - Previous Release

(Earlier changes not documented)
