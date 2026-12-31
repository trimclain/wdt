# WDT

Deploy a static website on Ubuntu with Express, Nginx, and optional Let's Encrypt HTTPS.

## Install

On your server, run the installer as your regular user.

```sh
curl -fsSL https://raw.githubusercontent.com/trimclain/wdt/main/install.sh | sh
```

To install elsewhere, replace `| sh` with `| sh -s -- --bin-dir "$HOME/bin"`.
If prompted, run the printed PATH command and add it to your shell startup file.

## Deploy

Make TCP port 80 reachable from the internet. For HTTPS, also open port 443.

1. In your DNS provider's dashboard, add two **A records**. Set the **Name** (or
   **Host**) to `@` for the main domain and `www` for its subdomain. Set both
   values to your server's public IPv4 address. Wait for both names to resolve
   before enabling HTTPS.
2. From your website directory, run `wdt install` using an account with `sudo`
   access. Enter your domain (for example, `example.com`) and an unused local
   port such as `3000`. If you enable HTTPS, enter an email address when
   prompted. If WDT installs the Node.js version manager `fnm`, open a new shell
   and rerun `wdt install` from the same directory.
3. Put your site's files, including `index.html`, in `public/` and start the app
   with `node app.js`. Nginx forwards requests from your domain to the local port.

## Troubleshooting

- **502 Bad Gateway** — Check that the app is running on the port you gave WDT.
- **Nginx setup failed** — Read the error WDT printed. Use `sudo nginx -t` to
  check the current configuration.
- **Certificate request failed** — Check that both names resolve to your
  server and that port 80 is reachable from the internet.

## Remove

Run `wdt uninstall` to remove the managed Nginx site. TLS certificates and
renewal settings are retained. To remove the CLI, run `rm ~/.local/bin/wdt` or
remove `wdt` from the directory you chose.

See `wdt --help` for commands. [MIT license](LICENSE).
