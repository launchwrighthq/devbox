# shellcheck, for the reason it went into the image this manifest generalises: a
# project test that parametrizes over every shell script it carries SKIPS the lot
# when the binary is missing, which is exactly how a whole set of tests dropped
# out of the remote gate's skip count with nobody told.
RUN apt-get update && apt-get install -y shellcheck \
    && rm -rf /var/lib/apt/lists/*
