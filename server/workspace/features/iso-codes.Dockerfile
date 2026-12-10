# The iso-codes data. A test that reads /usr/share/iso-codes directly and skips
# when it is absent ran on the laptop and was skipped in the first remote image,
# so the two gates covered different code and both reported green.
RUN apt-get update && apt-get install -y iso-codes \
    && rm -rf /var/lib/apt/lists/*
