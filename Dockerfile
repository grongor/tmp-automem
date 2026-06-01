# --- build stage -----------------------------------------------------------
FROM golang:1.24-alpine AS build
WORKDIR /src

# Copy module file first; go mod tidy resolves automemlimit + transitive deps
# and writes go.sum. (Build needs network access, which Docker has by default.)
COPY go.mod ./
COPY main.go ./
RUN go mod tidy

# Fully static binary so it runs on a bare alpine image.
RUN CGO_ENABLED=0 go build -trimpath -o /balloon .

# --- run stage -------------------------------------------------------------
FROM alpine:3.20
COPY --from=build /balloon /balloon
ENTRYPOINT ["/balloon"]
