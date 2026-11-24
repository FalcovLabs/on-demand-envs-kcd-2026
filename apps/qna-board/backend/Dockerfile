# The image is built for linux/amd64 and linux/arm64. The build stage runs
# on the build machine's own platform and Go cross-compiles for the target,
# which is much faster than compiling under emulation.
FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine3.24 AS builder
ARG TARGETOS
ARG TARGETARCH

WORKDIR /app
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -o qna-board-backend .

FROM alpine:3.24.4

RUN apk --no-cache add ca-certificates
COPY --from=builder /app/qna-board-backend /usr/local/bin/qna-board-backend

USER 1000
EXPOSE 8080

ENTRYPOINT ["qna-board-backend"]
