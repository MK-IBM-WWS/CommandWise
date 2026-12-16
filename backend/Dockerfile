FROM golang:1.25-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -o /out/commandwise .

RUN CGO_ENABLED=0 go build -trimpath -o /out/commandwise-lab-runner ./cmd/lab-runner

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/commandwise /usr/local/bin/commandwise
COPY --from=build /out/commandwise-lab-runner /usr/local/bin/commandwise-lab-runner
ENTRYPOINT ["/usr/local/bin/commandwise"]
