# Pull request screenshots

Use GitHub CLI 2.104.0 or later, which supports `--attach` on `gh pr create`,
`gh pr edit`, and `gh pr comment`. Keep local evidence in `/tmp` or an ignored
build/evidence directory. Attach only synthetic captures; public PR attachments
must not contain real transcripts, pairing credentials, or host details.

For example: `gh pr comment 123 --attach 'build/screenshots/notes.png#Notes library in dark mode'`.
To place an image inside body prose, attach the file and include a relative
Markdown image such as `![Notes library](./shot.png)` in the body. With
`--body-file`, that relative path resolves from the body file's directory.
A local Markdown path alone does not upload the image.

For a draft PR, use `gh pr create --draft --title '…' --body-file /tmp/body.md
--attach /tmp/shot.png`.
