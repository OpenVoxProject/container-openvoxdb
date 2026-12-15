# Migrations

## `latest` now follows OpenVoxDB 9

Images are built for both OpenVoxDB 8 and 9, and the floating `latest` and
`latest-alpine` tags now point at OpenVoxDB 9 instead of 8.

If you deploy `latest` or `latest-alpine`, your next pull is a major version
upgrade. OpenVoxDB applies its database schema migrations on startup, and
there is no way to roll the schema back, so back up the PostgreSQL database
before you upgrade.

To stay on OpenVoxDB 8, switch to the `8` or `8-alpine` tag, or pin a
specific version such as `8.19.0`.

OpenVoxDB 9 no longer ships `ezbake-functions.sh` or the `puppetdb start` and
`puppetdb stop` subcommands, so the OpenVoxDB 9 images leave them out. If you
build on top of this image, or run scripts from `/container-custom-entrypoint.d/`,
check that they don't rely on any of these.

## Image tags: build numbers replace `-main` and `-v<container.version>`

Images built from the `main` branch are now tagged `<openvoxdb.version>-<build>`
(for example `8.19.0-0` and `8.19.0-0-alpine`) instead of
`<openvoxdb.version>-main`. Git tags of this repository no longer publish
`<openvoxdb.version>-v<container.version>` images. See the
[version schema](README.md#version-schema) for how build numbers are assigned.

The old tags still exist, but they are no longer updated, so an image pinned to
one of them stops receiving fixes. Pulling them does not fail or warn. Switch to
one of the current tags:

| Old tag | Use instead |
| --- | --- |
| `<openvoxdb.version>-main` | `<openvoxdb.version>` to follow the latest build, or `<openvoxdb.version>-<build>` to pin one |
| `<openvoxdb.version>-main-alpine` | `<openvoxdb.version>-alpine`, or `<openvoxdb.version>-<build>-alpine` |
| `<openvoxdb.version>-v<container.version>` | `<openvoxdb.version>-<build>` |
| `<openvoxdb.version>-v<container.version>-alpine` | `<openvoxdb.version>-<build>-alpine` |

## Coming from a fixed UID release

The container runs with **group 0** and works under **any UID**.
File access is granted exclusively through group 0, and the UID of files on mounted volumes does not matter.
There is no `puppet` service account in the image anymore.

For existing volumes, run once:

```bash
chgrp -R 0 [PATH TO THE VOLUME]
chmod -R g+rwX [PATH TO THE VOLUME]
```

On Kubernetes/OpenShift using `fsGroup: 0` in the pod securityContext can be used to achieve the same.
