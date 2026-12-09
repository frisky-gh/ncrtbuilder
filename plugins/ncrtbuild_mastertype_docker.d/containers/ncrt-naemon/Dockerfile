
ARG APT_PROXY

FROM debian:trixie-slim
RUN test "$APT_PROXY" = "" || ( echo "Acquire::http::Proxy \"$APT_PROXY\";" >> /etc/apt/apt.conf )

RUN apt update && apt install --no-install-recommends -y \
	ansible iproute2 git vim \
	sysv-rc apache2 syslog-ng nullmailer cron sudo rsync curl \
	liburi-query-perl libhttp-daemon-perl libjson-xs-perl libtemplate-perl \
	libstring-random-perl libmime-encwords-perl libjson-perl libjson-xs-perl \
	libjson-pp-perl libemail-sender-perl libemail-mime-perl liburi-query-perl \
	libossp-uuid-perl libcarp-always-perl \
	locales-all \
	lv zsh strace lsof jq \
	golang

RUN sed -i -Ez -e 's|(\n[\t ]*chmod 0622[^\n]*\n[\t ]*#[^\n]*\n)([\t ]*)(start-stop-daemon.*\n[\t ]*[^\n>]*> >\()logger|\1\2trap "" HUP\n\2\3setsid logger|' /etc/init.d/nullmailer && \
	rm /etc/mailname && \
	ln -s nullmailer/defaultdomain /etc/mailname

#### Naemon / Thruk Installation

##
COPY --chown=root:root ./naemon.list /etc/apt/sources.list.d/naemon.list
COPY --chown=root:root ./naemon.asc /etc/apt/keyrings/naemon.asc
RUN	apt update && apt install --no-install-recommends -y \
	naemon naemon-core naemon-livestatus nagios-plugins nagios-nrpe-plugin thruk naemon-thruk

##
RUN	curl -L -o /etc/apt/keyrings/frisky-gh-repo.gpg \
        https://frisky-gh.github.io/mydebianrepo/frisky-gh-repo.gpg && \
	echo "deb [signed-by=/etc/apt/keyrings/frisky-gh-repo.gpg] https://frisky-gh.github.io/mydebianrepo/ ./" \
	> /etc/apt/sources.list.d/frisky-gh-repo.list && \
	apt update && apt install naemon2influx grafana-dashboard-helper runlevel4finit && \
	echo "ulimit -n 1024" > /etc/default/grafana-dashboard-helper

#### Init System Option

RUN	apt install --no-install-recommends -y finit && \
	rm /etc/finit.d/*.conf

COPY finit.conf /etc/finit.conf
COPY finit.d/   /etc/finit.d/
#COPY runlevel   /usr/sbin/runlevel

####

RUN	mkdir /opt/ncrtmaster \
	&& rsync -aSx /etc/naemon/ /etc/naemon_orig/ \
	&& rsync -aSx /var/lib/naemon/ /var/lib/naemon_orig/ \
	&& rsync -aSx /var/log/naemon/ /var/log/naemon_orig/ \
	&& rsync -aSx /etc/apache2/ /etc/apache2_orig/ \
	&& rsync -aSx /etc/thruk/ /etc/thruk_orig/ \
	&& rsync -aSx /etc/nullmailer/ /etc/nullmailer_orig/ \
	&& rsync -aSx /etc/syslog-ng/ /etc/syslog-ng_orig/ \
	&& rsync -aSx /etc/grafana-dashboard-helper/ /etc/grafana-dashboard-helper_orig/ \
	&& rsync -aSx /var/lib/grafana-dashboard-helper/ /var/lib/grafana-dashboard-helper_orig/ \
	&& rsync -aSx /var/log/grafana-dashboard-helper/ /var/log/grafana-dashboard-helper_orig/ \
	&& rsync -aSx /etc/default/ /etc/default_orig/

COPY --chown=root:root ./startup.sh ./healthcheck.sh /

ENTRYPOINT ["/sbin/finit"]
