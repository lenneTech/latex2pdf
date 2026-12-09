# latex2pdf

Docker image that converts LaTeX into PDF with pdflatex (TeX Live), for linux/amd64 and linux/arm64.

Docker Hub: https://hub.docker.com/r/lennetech/latex2pdf

## Usage

`docker-compose.yml`:

```yaml
  latex2pdf:
    image: lennetech/latex2pdf:2
    ports:
      - 127.0.0.1:80:80
    environment:
      - LATEX_STRICT=true
      - LATEX_INPUTS=/assets
    volumes:
      - /PATH_TO_ASSETS_DIR:/assets:ro
```

Start it with `docker compose up` and send the LaTeX document in the body of a POST request:

```sh
curl --data-binary "@/path/to/document.tex" --output ./document.pdf http://localhost
```

pdflatex runs twice, so references and the table of contents resolve.

## Assets

Assets (images, `.sty`, `.tex` files …) come from a mounted directory such as `/assets`:

- With `LATEX_INPUTS=/assets` they are referenced relative to it, e.g. `\includegraphics{images/logo.png}`.
  This also works in strict mode, where the files must be readable for all users
  (e.g. `chmod -R o+rX /PATH_TO_ASSETS_DIR`), because pdflatex runs as an unprivileged user.
- Without strict mode they can also be referenced with the absolute path, e.g.
  `\includegraphics{/assets/images/logo.png}`.

## Configuration

| Variable | Default | Effect |
|----------|---------|--------|
| `LATEX_STRICT` | `false` | `true` switches on strict mode, see [Security](#security). Version 3 always runs in strict mode. |
| `LATEX_INPUTS` | not set | Directories searched for relative paths, e.g. `/assets`; several are separated by `:` and searched in this order. Not set or empty: only absolute paths work (and only outside strict mode). |
| `LATEX_TOKEN` | not set | If set, every request except `GET /health` needs the header `Authorization: Bearer <token>`. |
| `LATEX_TIMEOUT` | `60` | Seconds both pdflatex passes may take together; `0` means no limit. |
| `LATEX_MAX_BODY_MB` | `10` | Maximum size of the LaTeX document in MB. |
| `LATEX_CONCURRENCY` | number of CPU cores | Documents compiled at the same time (at most 5000). |
| `LATEX_QUEUE` | `100` | Further requests that wait for a free slot; beyond that the service answers 503. |
| `PORT` | `80` | Port inside the container. |

## API

| Request | Response |
|---------|----------|
| `POST /` with the LaTeX document as body | `200` with the PDF (`application/pdf`) |
| | `400` LaTeX error (`LaTeX Syntax Error` and the error lines of the log), timeout, a document without pages, empty body, or a method other than POST |
| | `401` token missing or wrong (only with `LATEX_TOKEN`) |
| | `413` document larger than `LATEX_MAX_BODY_MB` |
| | `503` all slots and the queue are busy |
| `GET /health` | `200 OK`, also without token |

Error responses are plain text.

## Security

The service compiles any LaTeX it receives. Keep it reachable for trusted services only, and set
`LATEX_TOKEN` when other services share the network.

- **Strict mode** (`LATEX_STRICT=true`, always on in version 3):
  - TeX's file commands (`\input`, `\openin`, `\includegraphics` …) read only the document's own
    files, the `LATEX_INPUTS` directories and the TeX Live tree. Absolute paths such as
    `/assets/images/logo.png` and `../` paths are refused; use relative paths with `LATEX_INPUTS`.
  - Every parallel pdflatex run has its own unprivileged user and a temporary directory only that
    user can enter. A document therefore reads neither the environment of the server (e.g.
    `LATEX_TOKEN`) nor another document that is compiled at the same time.
  - Some pdfTeX commands, e.g. `\pdfobj stream file`, bypass TeX's read restriction and can still
    read files that every user in the container may read. Keep secrets out of such files: no
    world-readable secret files in mounts, and on Kubernetes `automountServiceAccountToken: false`.
  - The user switch needs the server to run as root inside the container, which is the default. If
    your platform only allows non-root containers, strict mode still works, but every pdflatex run
    shares the server's user; the service logs a warning at startup.
- **Without strict mode** a document can read every file in the container, e.g.
  `\input{/etc/passwd}`, and pdflatex runs as root.
- **Writing:** pdflatex writes only into its temporary directory, which is removed afterwards, and
  runs only the restricted shell-escape commands of TeX Live. Commands a document starts (e.g.
  bibtex) end together with pdflatex.
- **`LATEX_INPUTS` directories** are searched before the TeX Live tree, so a file there replaces a
  package or configuration file of the same name (e.g. `graphics.cfg`) in every document. Put only
  trusted files into them and mount them read-only. Store user uploads under generated file names or
  outside the search path.
- **Limits:** `LATEX_TIMEOUT`, `LATEX_MAX_BODY_MB`, `LATEX_CONCURRENCY` and `LATEX_QUEUE` keep an
  endless loop or a flood of requests from blocking the service. pdflatex is stopped when the client
  disconnects, the PDF is streamed from disk, and a client that stops reading it for 60 s is
  disconnected.

## Versions

| Tag | Content |
|-----|---------|
| `2`, `2.2`, `2.2.0` | Compatible with 2.0: strict mode is opt-in, the container runs as root. |
| `3`, `latest` | Strict mode always on, the container runs as the `node` user. |

## Development

Build:

```sh
docker build -t latex2pdf:test .
```

Test (needs Docker, curl and `pdftotext` from poppler-utils):

```sh
test/run.sh latex2pdf:test
```

The tests start the image in several configurations and check behavior, limits and attacks. Every
attack also runs once with the protection switched off, to prove that it would work there. GitHub
Actions runs them for every pull request.

### Release to Docker Hub

```sh
docker login --username=USERNAME   # access token with Read & Write
docker buildx build --platform linux/amd64,linux/arm64 \
  --label org.opencontainers.image.version=VERSION \
  -t lennetech/latex2pdf:VERSION -t lennetech/latex2pdf:MINOR -t lennetech/latex2pdf:MAJOR --push .
```

Add `-t lennetech/latex2pdf:latest` for the newest major version only.
