# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# Optional local comstock-typical checkout. Empty by default; to build against a local checkout pass
#   --build-context typical-local=<dir>
# where <dir> holds comstock-typical.gemspec, lib/ and data/ (build_apptainer_image.ps1 stages this
# when the active comstock-typical line in resources/Gemfile uses path:).
FROM scratch AS typical-local

# Optional local osm2contam checkout, for the CONTAM coupling measures. Empty by default; to build
# it in pass
#   --build-context osm2contam-local=<dir>
# where <dir> holds osm2contam's pyproject.toml, uv.lock, .python-version and osm2contam/
# (build_apptainer_image.ps1 -Osm2Contam <checkout> stages this). Without it the image has no osm2contam.
FROM scratch AS osm2contam-local

# OpenStudio base image (https://hub.docker.com/r/nrel/openstudio/tags)
FROM nrel/openstudio:3.11.0 as os-base

LABEL maintainer="Henry (Ry) Horsey henry.horsey@nrel.gov"

# Ensure CA tooling exists in this stage (needed for Bundler TLS verification)
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      openssl \
      curl \
    && rm -rf /var/lib/apt/lists/*

# Copy the Gemfile from the ComStock Repo into the container
COPY /resources/Gemfile /var/oscli/

# Copy the local comstock-typical checkout (a no-op without --build-context typical-local=<dir>) and, if
# one was supplied, point the active comstock-typical gem line at it. A path gem is used in place rather
# than installed into the bundle path, so it ships in the final image with the rest of /var/oscli.
COPY --from=typical-local / /var/oscli/comstock-typical/
RUN if [ -f /var/oscli/comstock-typical/comstock-typical.gemspec ]; then \
      sed -i "s|^\s*gem 'comstock-typical'.*|gem 'comstock-typical', path: '/var/oscli/comstock-typical'|" /var/oscli/Gemfile \
      && grep -n "^\s*gem 'comstock-typical'" /var/oscli/Gemfile; \
    fi

# Install NREL root certs (current version per nrel-certs repo)
RUN mkdir -p /usr/local/share/ca-certificates && \
  curl -fsSLk -o /usr/local/share/ca-certificates/nrel_root.crt https://raw.github.nrel.gov/TADA/nrel-certs/v20251216/certs/nrel_root.pem && \
  curl -fsSLk -o /usr/local/share/ca-certificates/nrel_xca1.crt https://raw.github.nrel.gov/TADA/nrel-certs/v20251216/certs/nrel_xca1.pem && \
  update-ca-certificates && \
  ln -sf /etc/ssl/certs/ca-certificates.crt /usr/lib/ssl/cert.pem && \
  ln -sfn /etc/ssl/certs /usr/lib/ssl/certs

# Force runtimes (Ruby/Bundler/OpenSSL/curl) to use the system trust store
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
ENV SSL_CERT_DIR=/etc/ssl/certs
ENV CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt

# Install custom gems
RUN bundle config set git.allow_insecure true \
    && bundle config set path /var/oscli/gems/ \
    && bundle config set without 'test' \
    && bundle install --gemfile /var/oscli/Gemfile \
    && openstudio --verbose --bundle /var/oscli/Gemfile --bundle_path /var/oscli/gems --bundle_without test gem_list \
    && bundle config

# Remove blobs from gems installed through git
RUN rm -rf /var/oscli/gems/ruby/3.2.0/bundler/gems/**/.git \
    /var/oscli/gems/ruby/3.2.0/bundler/gems/**/test \
    /var/oscli/gems/ruby/3.2.0/cache/bundler


# osm2contam, in its own CPython 3.12 environment at /opt/osm2contam. 3.12 because EnergyPlus 25.2
# embeds 3.12 and the coupling runs inside it as a PythonPlugin, so its compiled packages (contamxpy,
# numpy, pydantic-core) must be cp312. Its own environment, not PYTHONPATH, because the python3.11
# tools below (GHEDesigner, PySAM, numpy<2) would otherwise import osm2contam's 3.12 numpy. The
# measures run /opt/osm2contam/bin/python (OSM2CONTAM_PYTHON), and the plugin shim adds that
# interpreter's site-packages itself, so nothing else needs to find it. uv installs exactly what
# osm2contam's uv.lock pins; contamxpy has no Linux wheel and is compiled from its sdist, which
# carries the Linux ContamX library. Built in its own stage so the compiler stays out of the image.
FROM ubuntu:24.04 AS osm2contam-build
COPY --from=ghcr.io/astral-sh/uv:0.11.6 /uv /usr/local/bin/uv
# the build fetches packages from PyPI, so it needs the same trust store as the stage above
COPY --from=os-base /usr/local/share/ca-certificates/ /usr/local/share/ca-certificates/
COPY --from=osm2contam-local / /src/osm2contam/
RUN echo 'Acquire::Retries "10";' > /etc/apt/apt.conf.d/80-retries
RUN if [ -f /src/osm2contam/pyproject.toml ]; then \
      apt-get update && apt-get install -y --no-install-recommends \
          build-essential python3.12 python3.12-dev ca-certificates \
      && rm -rf /var/lib/apt/lists/* \
      && cd /src/osm2contam \
      && SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt UV_NATIVE_TLS=1 \
         UV_PROJECT_ENVIRONMENT=/opt/osm2contam UV_PYTHON_DOWNLOADS=never \
         UV_LINK_MODE=copy UV_COMPILE_BYTECODE=1 \
         uv sync --frozen --no-dev --no-editable --python /usr/bin/python3.12 \
      && cp REVISION /opt/osm2contam/REVISION \
      && /opt/osm2contam/bin/python -c "import osm2contam, contamxpy, openstudio; print('osm2contam', osm2contam.__version__, 'openstudio', openstudio.openStudioVersion())"; \
    else \
      mkdir -p /opt/osm2contam; \
    fi


# Create a slimmer container without development libraries leftover by OpenStudio
# Must match the glibc of the nrel/openstudio:3.11.0 base (Ubuntu 24.04, glibc 2.39);
# an older base like 22.04 lacks GLIBC_2.38 and the copied openstudio binaries fail to load.
FROM ubuntu:24.04 AS os-comstock

ARG OPENSTUDIO_VERSION=3.11.0
ARG OPENSTUDIO_VERSION_EXT=""
ENV OPENSTUDIO_VERSION=3.11.0

# copy executable and energyplus from install
COPY --from=os-base /usr/local/openstudio-${OPENSTUDIO_VERSION}${OPENSTUDIO_VERSION_EXT}/ /usr/local/openstudio-${OPENSTUDIO_VERSION}${OPENSTUDIO_VERSION_EXT}/
COPY --from=os-base /var/oscli/ /var/oscli/

ENV DEBIAN_FRONTEND=noninteractive
ENV TZ=Etc/UTC
RUN ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone

# Retry failed apt downloads. The deadsnakes PPA (Launchpad) intermittently answers 503,
# and without retries a single failed .deb fails the whole build.
RUN echo 'Acquire::Retries "10";' > /etc/apt/apt.conf.d/80-retries

RUN apt-get update && apt-get install -y --no-install-recommends \
            libdbus-glib-1-2 \
            libglu1 \
            libssl-dev \
            libpng-dev \
            libgdbm-dev \
            libgomp1 \
            libgl-dev \
            libglib2.0-dev \
            wget \
            build-essential \
            curl \
            ca-certificates \
            openssl \
    && rm -rf /var/lib/apt/lists/*

# osm2contam's environment (empty unless the build was given osm2contam-local). Its interpreter is a
# link to Ubuntu's own python3.12, installed here before the deadsnakes PPA is added below so the
# package is the one the environment was built against.
COPY --from=osm2contam-build /opt/osm2contam/ /opt/osm2contam/
RUN if [ -f /opt/osm2contam/pyvenv.cfg ]; then \
      apt-get update && apt-get install -y --no-install-recommends python3.12 \
      && rm -rf /var/lib/apt/lists/*; \
    fi
ENV OSM2CONTAM_PYTHON=/opt/osm2contam/bin/python
# The EnergyPlus osm2contam runs for its own sizing pass: the one OpenStudio bundles. osm2contam
# also finds it beside `openstudio` on PATH; this names it outright.
ENV ENERGYPLUS_DIR=/usr/local/openstudio-${OPENSTUDIO_VERSION}${OPENSTUDIO_VERSION_EXT}/EnergyPlus

# Install NREL root certs (current version per nrel-certs repo)
RUN mkdir -p /usr/local/share/ca-certificates && \
    curl -fsSLk -o /usr/local/share/ca-certificates/nrel_root.crt https://raw.github.nrel.gov/TADA/nrel-certs/v20251216/certs/nrel_root.pem && \
    curl -fsSLk -o /usr/local/share/ca-certificates/nrel_xca1.crt https://raw.github.nrel.gov/TADA/nrel-certs/v20251216/certs/nrel_xca1.pem && \
    update-ca-certificates

# Force curl/python/etc. to use the system trust store in this final image too
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
ENV SSL_CERT_DIR=/etc/ssl/certs
ENV CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt

RUN apt-get update && apt-get install -y \
    software-properties-common tzdata && \
    add-apt-repository -y ppa:deadsnakes/ppa && \
    apt-get update && \
    apt-get install -y python3.11 python3.11-dev python3.11-distutils curl && \
    curl -sS https://bootstrap.pypa.io/get-pip.py -o get-pip.py && \
    python3.11 get-pip.py --ignore-installed && \
    rm get-pip.py

RUN apt-get update && apt-get install -y git
RUN python3.11 -m pip install --upgrade pip
RUN python3.11 -m pip install git+https://github.com/betsrg/GHEDesigner.git@0436e75834255327fbc33372d2e230c5a7a50a49
RUN python3.11 -m pip install "numpy<2"
RUN python3.11 -m pip install NREL-PySAM==4.2.0

RUN ghedesigner --help

# link executable from /usr/local/bin
RUN ln -s /usr/local/openstudio-${OPENSTUDIO_VERSION}${OPENSTUDIO_VERSION_EXT}/bin/openstudio /usr/local/bin/openstudio
ENV LC_ALL=C

VOLUME /var/simdata/openstudio
WORKDIR /var/simdata/openstudio

# Ensure that openstudio can load the custom gems
# Must exclude the same 'test' group that was skipped during `bundle install` in the os-base stage;
RUN openstudio --verbose --bundle /var/oscli/Gemfile --bundle_path /var/oscli/gems --bundle_without test gem_list

# Ensure osm2contam, if built in, runs in the final image: its CLI, and contamxpy's compiled library
RUN if [ -f /opt/osm2contam/pyvenv.cfg ]; then \
      cat /opt/osm2contam/REVISION \
      && /opt/osm2contam/bin/python -m osm2contam --help > /dev/null \
      && /opt/osm2contam/bin/python -c "import contamxpy, osm2contam; print('osm2contam', osm2contam.__version__, 'with contamxpy')"; \
    fi
