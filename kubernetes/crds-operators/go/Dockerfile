# Builds the Go operator into a small image: compile in the Go image, then copy the one static
# binary into distroless (no shell, no package manager), running as a non-root user.
FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN go vet ./... && go test ./... && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /operator .

FROM gcr.io/distroless/static-debian13:nonroot
COPY --from=build /operator /operator
USER 65532:65532
ENTRYPOINT ["/operator"]
