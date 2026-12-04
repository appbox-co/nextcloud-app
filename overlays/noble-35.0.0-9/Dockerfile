# Nextcloud 35.0.0-9: the released 35.0.0-8 image with one file changed,
# /app-sources/eurooffice.sh.
#
# With Euro-Office on, 35.0.0-8 enabled the Nextcloud Office connector before
# the Document Server answered. The connector's background check, every 5
# minutes, could then run while the Document Server was starting, save the
# error and hide the editor until a later check passed: after a boost the
# editor came back only after about 9 minutes. eurooffice.sh now enables the
# connector once the Document Server answers and runs the connector's own
# check then, after a boost and after every container start.
FROM repo.cylo.net/nextcloud@sha256:b387f9fe6f0ade48c6533a33d6dd0a4e2f67349d09748ed7a519b3e66cd8442b

COPY --chmod=0755 eurooffice.sh /app-sources/eurooffice.sh
