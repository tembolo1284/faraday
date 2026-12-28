FROM scratch
COPY root/ /
ENV PATH=/usr/bin:/bin LC_ALL=C
WORKDIR /paper
USER 10001:10001
ENTRYPOINT ["/bin/bash","-ec","/bin/bash run-paper.sh /tmp/run >&2 && exec /usr/bin/tar --numeric-owner -C /tmp -cf - run"]
