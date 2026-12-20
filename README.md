# tak-builder

Builds a TAK Server from scratch with one command: OS prep, TAK install (native package or Docker),
certificates, admin and user setup, and client data packages. Supports TAK Server 5.7, 5.8
and 5.9, following each version's Configuration Guide.

## Quick start

1. Download installers from tak.gov and drop them in `installers/` (keep as many versions as you like):
   - `takserver_<ver>_all.deb` for Ubuntu 22.04 (24.04 for 5.9+) / Raspberry Pi OS 64-bit
   - `takserver-<ver>.noarch.rpm` for Rocky / RHEL 8–9
   - `takserver-docker-<ver>.zip` for Docker on any of the above
2. Copy this folder to the fresh server:
   `scp -r tak-builder user@SERVER:~`
3. On the server:
   `cd ~/tak-builder && sudo ./takbuild.sh`

The script detects the OS and hardware and asks which TAK Server version to install (the newest one you
have an installer for is the default). Then it asks for anything not in the config, shows a summary, and
builds the server.

While it builds, the screen shows only a progress bar, any warnings, and questions that need an answer.
All command output goes to `takbuild.log`. If something fails, you see what it was doing, the last lines
of the log, and where the full log is. Use `-v` to see all output scroll by instead.

## Versions

Each version needs different things, and the script handles them:

| Version | Java | PostgreSQL | Also                                                                              |
|---------|------|------------|-----------------------------------------------------------------------------------|
| 5.7     | 17   | 15         |                                                                                   |
| 5.8     | 17   | 18         | Upgrading from 5.7 runs `upgrade-db.sh` (it asks questions)                       |
| 5.9     | 25   | 18         | Java 25 from Eclipse Temurin on Rocky/RHEL 8; opens 8090/udp (QUIC); new Docker DB volume path; Ubuntu 24.04 supported, Pi OS needs Debian 13+ |

- Installing a newer version over an older native install upgrades it. Downgrading is refused.
- On Docker, each version keeps its database in its own `db-data-<version>` folder. The script offers to
  stop another version's running containers, which would otherwise hold the ports.
- A version newer than 5.9 is allowed with a warning, using the 5.9 requirements.

When it's done, `output/<host>-<timestamp>/` holds:
- `packages/<user>.zip`: import into ATAK / WinTAK / iTAK to connect
- `admin/admin.p12`: import into your browser for https://SERVER:8443
- `takbuild.log`: full log of the run

## Firewall

The script does not touch the host firewall. Make sure clients can reach 8089/tcp (client TLS),
8443/tcp (web admin) and 8446/tcp (cert enrollment), plus 8090/udp (QUIC) on 5.9+.

## Saved configs

`config/default.conf` documents every setting. For repeat builds, copy an example and edit it:

```
cp config/examples/cloud-vps.conf config/client-x.conf
sudo ./takbuild.sh -c config/client-x.conf        # prompts, prefilled from the config
sudo ./takbuild.sh -c config/client-x.conf -y     # no prompts at all
```

| Example                | For                                                                  |
|------------------------|----------------------------------------------------------------------|
| `raspberry-pi.conf`    | Pi 4/5 field kit: runs `takserver-noplugins`, longer startup timeout |
| `cloud-vps.conf`       | VPS with a public IP, custom cert password, user group               |
| `docker-lab.conf`      | Throwaway lab server from the Docker bundle                          |

## Options

```
-c, --config FILE     settings file layered over config/default.conf
-V, --version 5.9     skip the version menu (or set TAK_VERSION in the config)
-i, --installer FILE  skip the version and installer menus
-y, --yes             unattended
-v, --verbose         show all command output instead of the progress bar
    --force-certs     back up existing certs and create a new CA
```

## Re-running

Safe to re-run on the same machine. An installed package, running containers and existing certificates
are detected and kept, so re-running with more names in `USERS` just adds those users and their packages.

## Starting over

If a server isn't behaving, wipe TAK Server completely and build again:

```
sudo ./takremove.sh          # shows what it found; type "remove" to go ahead
sudo ./takbuild.sh
```

It removes native installs (the package, services, `/opt/tak`, the `tak` user, the SELinux policy) and
Docker installs (TAK containers, images, networks and `/opt/tak-docker`, database data included).
Certificates and CoreConfig are backed up to `output/<host>-removed-<timestamp>/backup` first.

PostgreSQL is removed completely if TAK is its only user. If other databases exist, only TAK's database
(`cot`) and user are dropped. Docker, Java, package repos and earlier `output/` folders are left alone.

```
-y, --yes             no questions
    --no-backup       skip the certificate backup
    --purge-postgres  always remove PostgreSQL completely
    --keep-postgres   never remove PostgreSQL, only TAK's database
-c, --config FILE     only needed if your build config changed DOCKER_BASE_DIR / DOCKER_DB_DIR
```

## Certificates

The script creates a root CA, then an intermediate CA signed by the root (`INTERMEDIATE_CA_NAME`,
default `TAK-INTERMEDIATE-CA`). The server certificate is signed by the root, and every client
certificate, admin included, is signed by the intermediate. Clients still get `truststore-root.p12`,
which validates the server. The server's client truststore (port 8089 and 8443) is set to
`truststore-<intermediate>.jks`, which holds the intermediate and the root. That matters for WinTAK:
it sends only its own certificate, not the chain, so a root-only truststore rejects it ("peer not
verified") and the connection flaps. ATAK sends the chain and works either way.

Data packages list the certificates on the connection itself (`caLocation0`, `certificateLocation0`, …)
as well as app-wide, so one package imports in ATAK, WinTAK and iTAK.

**Servers built before this fix:** re-run the build to update CoreConfig, or change line 59 of
`/opt/tak/CoreConfig.xml` by hand from `truststore-root.jks` to `truststore-<intermediate>.jks`
(not the federation line, which uses `fed-truststore.jks`) and restart TAK.
Set `INTERMEDIATE_CA_NAME=""` to have the root sign client certificates too.

On a server built before this setting existed, re-running creates the intermediate and signs only
*new* users with it. `--force-certs` reissues everything from a new root and intermediate (existing
data packages then stop working).

## Hardware handling

- Raspberry Pi or less than 8 GB RAM: recommends the `takserver-noplugins` service (messaging + API only),
  otherwise the full `takserver`. Native installs ask which one to use, with the recommendation as the
  default; the summary shows the choice and why. `TAK_SERVICE` in a config skips the question.
- Warns below the guide's minimums (4 cores, 8 GB RAM, 40 GB disk).
- Two-server installs, the hardened Docker bundle and Federation Hub are not handled yet.
