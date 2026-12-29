FROM scratch
COPY root/ /
ENV PATH=/usr/local/bin LC_ALL=C
USER 10001:10001
ENTRYPOINT ["/usr/local/bin/desk"]
