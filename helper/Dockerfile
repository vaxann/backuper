FROM alpine:3.21
RUN apk add --no-cache sqlite tar setpriv
COPY snapshot.sh /snapshot.sh
ENTRYPOINT ["/bin/sh", "/snapshot.sh"]
