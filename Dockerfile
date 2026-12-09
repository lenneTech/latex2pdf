FROM node:26.14.0-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb

# TeX Live, and tini as init process: forwards signals, reaps orphaned processes
RUN apk add --no-cache texmf-dist texlive-full tini

# The app has no npm dependencies
WORKDIR /var/www/latex2pdf
COPY package.json app.js ./

# The server runs as root so it can start every pdflatex run as its own unprivileged user.
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
  CMD wget -q -O /dev/null "http://127.0.0.1:${PORT:-80}/health" || exit 1

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "app.js"]
