# latex2pdf

Docker Image to convert LaTeX to PDF

You can find this image in Docker Hub:
https://hub.docker.com/repository/docker/lennetech/latex2pdf

Integration in `docker-compose.yml`:
```
  latex2pdf:
    image: lennetech/latex2pdf
    ports:
      - 127.0.0.1:80:80
    environment:
      - LATEX_INPUTS=/assets
    volumes:
      - /PATH_TO_ASSETS_DIR:/assets:ro
```
and start with `docker-compse up`

Usage via POST request with LaTeX in body:
```
curl --data-binary "@/path/to/latex/file" --output ./latex.pdf http://localhost
```

Assets (like images, `.sty` or `.tex` files) are taken from the `/assets` mount (see `volumes` in
`docker-compose.yml`). Reference them with the absolute path, e.g. `\includegraphics{/assets/images/logo.png}`.

To reference them relative to the mount, e.g. `\includegraphics{images/logo.png}`, set the environment
variable `LATEX_INPUTS` (see `environment` in `docker-compose.yml`):

| Value | Effect |
|-------|--------|
| not set or empty | no asset directory is searched, only absolute paths work (behavior up to 2.0.0) |
| `/assets` | relative paths resolve against `/assets` |
| `/assets:/templates` | several directories, separated by `:`, searched in this order |

### Security

- The directories in `LATEX_INPUTS` are searched before the TeX Live tree, so a file there replaces a
  package or configuration file of the same name (e.g. `graphics.cfg`) in every document. Put only trusted files
  into them and mount them read-only. Store user uploads under generated file names or outside the
  search path and reference them with an absolute path.
- The service compiles any LaTeX it receives and can read every file in the container. Never expose it
  publicly; only trusted services should be able to reach it.

## Development & Deployment

### Build
```
docker build -t latex2pdf .
```

### Run

Run with name
```
docker run -dp 80:80 latex2pdf
```

### Stop
```
docker stop $(docker ps -a -q --filter ancestor=latex2pdf --format="{{.ID}}")
```

### Stop and remove
```
docker rm $(docker stop $(docker ps -a -q --filter ancestor=latex2pdf --format="{{.ID}}"))
```

### Build and push to Docker Hub

Install docker:
[https://docs.docker.com/get-started/#download-and-install-docker-desktop](https://docs.docker.com/get-started/#download-and-install-docker-desktop)

```
docker login --username=USERNAME
    ENTER ACCESS_TOKEN
docker buildx create --use
docker buildx build --platform linux/amd64,linux/arm64 --push -t lennetech/latex2pdf:latest .
```

For multiple tags:

```
docker login --username=USERNAME
    ENTER ACCESS_TOKEN
docker buildx create --use
docker buildx build --platform linux/amd64,linux/arm64 -t lennetech/latex2pdf:VERSION -t lennetech/latex2pdf:latest .
docker push lennetech/latex2pdf --all-tags
```

(see [How to build x86 (and others!) Docker images on an M1 Mac](https://jaimyn.com.au/how-to-build-multi-architecture-docker-images-on-an-m1-mac/))

## Sources

### Documentation
- [Orientation and setup](https://docs.docker.com/get-started/)
- [Build and run your image](https://docs.docker.com/get-started/part2/)
- [Share images on Docker Hub](https://docs.docker.com/get-started/part3/)

### Reference
- [Dockerfile](https://docs.docker.com/engine/reference/builder/)
- [docker_login](https://docs.docker.com/engine/reference/commandline/login/)
- [docker build](https://docs.docker.com/engine/reference/commandline/build/)
- [docker push](https://docs.docker.com/engine/reference/commandline/push/)
