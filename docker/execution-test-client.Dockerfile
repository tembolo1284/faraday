FROM scratch

COPY --chmod=0555 planck-live-linux-amd64 /planck-live

USER 65532:65532

ENTRYPOINT ["/planck-live"]
CMD ["--ignored", "--exact", "live_two_client_partial_fill", "--nocapture"]
