# Calendar and contacts

Use the desktop end of the SSH tunnel in Evolution. For a forward
written as `-L 127.0.0.1:PORT:127.0.0.1:4000`, replace `PORT` below
with the first port number. The last number belongs to RustiCal on
the server.

| Collection | Desktop address |
| --- | --- |
| Calendars | `http://127.0.0.1:PORT/caldav/` |
| Contacts | `http://127.0.0.1:PORT/carddav/` |

Keep the existing account name. Use the desktop application password
in the client's credential prompt. Keep the web login separate. Leave
both passwords out of URLs, command arguments and logs.

To check the server without starting a sync, run this on the server.

```sh
systemctl --user show rustical.service -p ActiveState -p Result
```

On the desktop, check that the SSH forward listens on the local port
before editing an account. A listening port alone cannot confirm a
successful import. If the last import succeeded, refresh the collection
list and select the missing calendar before changing any settings.
