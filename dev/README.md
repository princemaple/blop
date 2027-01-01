# Blop preview

A small Phoenix app that shows a mailbox through Blop, for trying out changes to the library. It is
not part of the Hex package.

![A message with an attachment](https://github.com/user-attachments/assets/26cefefd-cd62-42b7-af71-66ab3f3c2ee4)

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
- `lib/preview/fake_server.ex` is an IMAP server that misbehaves on purpose: rejections mixed with
  updates, IDLE ended by the server, slow and stalled downloads. Choose **Connect to the fake
  server** on the login page. Each folder is a scenario, and its message says what should happen.
- `lib/preview_web/` has the page.

## Screenshots

The calls panel, with each `Blop.Client` call and its result:

![Blop calls panel](https://github.com/user-attachments/assets/7d5917fc-c4c3-4ea6-87dd-804481011bb0)

- Reading: [message list](https://github.com/user-attachments/assets/f4334b4c-ddc0-4c6f-903e-6377e37350bd), [inline image](https://github.com/user-attachments/assets/2f53a772-8d53-4137-808a-6942947fddc4),
  [GB2312 body](https://github.com/user-attachments/assets/0f5b3d78-7479-4478-9b04-da845cd8b0e2), [MIME parts](https://github.com/user-attachments/assets/130c909d-6b3f-4068-a53e-615088bfa8ff)
- Changing: [appended message](https://github.com/user-attachments/assets/3f247cfb-4777-4806-878b-bc4c88ab00da),
  [marked read](https://github.com/user-attachments/assets/cef294fa-15fc-49a8-bca2-661fd9ef1dd0), [new mail through IDLE](https://github.com/user-attachments/assets/aaf17480-f7c9-4b9e-93ba-76a36da61ddc)
- Errors: [wrong password](https://github.com/user-attachments/assets/a58d0096-3cc7-4654-bc01-5968b24765bb), [unknown folder](https://github.com/user-attachments/assets/d28e42cf-1e7a-46e7-8f66-0128f4f1589a),
  [dropped connection](https://github.com/user-attachments/assets/45761097-70e3-42bb-99f9-6fecf8e74a74)
- [Hostile HTML mail](https://github.com/user-attachments/assets/e2bc763d-fbc2-4c9e-8655-81e7005e68c5), where no script runs
- [Phone layout](https://github.com/user-attachments/assets/fdb7ae74-bc8a-492b-9da4-adce94fd1cc3)

More are in [#68](https://github.com/princemaple/blop/pull/68#issuecomment-8270108793).
