# Blop preview

A small Phoenix app that shows a mailbox through Blop, for trying out changes to the library. It is
not part of the Hex package.

```sh
docker compose up -d mail   # from the repository root: a local GreenMail server
cd dev
mix deps.get
mix run --no-halt
```

Open <http://localhost:4040> (set `PORT` to change it). The form is filled in for GreenMail. After
connecting, **Add sample mail** creates folders and messages with attachments, nested parts, an
inline image and a GB2312 body. Any other IMAP account works too. The app only listens on the
loopback interface, and credentials are only kept in memory. Styling is loaded from a CDN.

## Trying a change

Edit Blop's source and refresh the page: both Blop and this app are recompiled. **Blop calls** at
the bottom of the page lists each `Blop.Client` call with its time and result, and the terminal
shows the IMAP traffic, including message contents.

- `lib/preview/session.ex` owns the connection. Its docs show how to call a new client function.
- `lib/preview/mail.ex` has the Blop calls behind the page.
- `lib/preview/samples.ex` has the sample messages. Add one that reproduces your bug.
- `lib/preview_web/` has the page.
