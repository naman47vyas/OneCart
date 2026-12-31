FROM golang:1.26-alpine AS build
WORKDIR /src
COPY services/api/go.mod services/api/go.sum ./
RUN go mod download
COPY services/api ./
RUN CGO_ENABLED=0 go build -trimpath -o /out/ ./cmd/...

# One-shot jobs: migrations, test logins, demo. The scripts are mounted.
FROM alpine:3.22 AS tools
RUN apk add --no-cache bash curl jq postgresql17-client
WORKDIR /app

FROM alpine:3.22 AS fake-stripe
COPY --from=build /out/fakestripe /usr/local/bin/
USER nobody
CMD ["fakestripe"]

# Last, so that a plain "docker build ." makes the service.
FROM alpine:3.22 AS api
RUN apk add --no-cache ca-certificates
COPY --from=build /out/api /usr/local/bin/
USER nobody
CMD ["api"]
