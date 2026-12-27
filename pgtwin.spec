#
# spec file for package pgtwin
#
# Copyright (c) 2025 SUSE LLC
#
# All modifications and additions to the file contributed by third parties
# remain the property of their copyright owners, unless otherwise agreed
# upon. The license for this file, and modifications and additions to the
# file, is the same license as for the pristine package itself (unless the
# license for the pristine package is not an Open Source License, in which
# case the license is the MIT License). An "Open Source License" is a
# license that conforms to the Open Source Definition (Version 1.9)
# published by the Open Source Initiative.

Name:           pgtwin
Version:        1.8.8
Release:        0
Summary:        PostgreSQL 2-Node High Availability OCF Resource Agent
License:        GPL-2.0-or-later
Group:          Productivity/Clustering/HA
URL:            https://github.com/azouhr/pgtwin
Source0:        %{name}-%{version}.tar.xz
BuildArch:      noarch

# Runtime dependencies
Requires:       pacemaker >= 3.0
Requires:       postgresql-server >= 17
Requires:       resource-agents
Requires:       iproute2
Requires:       bash
Requires:       gawk
Requires:       grep
Requires:       util-linux
# stallguard
Requires:       nftables
Requires:       python3
# by file: the package names differ between distributions
Requires:       /usr/bin/xmllint
Requires:       /usr/bin/hostname
Requires:       /usr/bin/pgrep
Requires:       /usr/bin/ping
Requires:       /usr/bin/getent

# Build dependencies (minimal for noarch shell script)
BuildRequires:  bash

%description
pgtwin (PostgreSQL Twin) is a production-ready OCF resource agent for
managing PostgreSQL 17+ in a 2-node High Availability cluster using
Pacemaker and Corosync.

Features:
- Physical streaming replication with zero data loss
- Automatic failover with 30-60 second recovery time
- Virtual IP (VIP) management for transparent client reconnection
- Automatic configuration validation (prevents split-brain scenarios)
- pg_rewind support for fast timeline synchronization
- Asynchronous pg_basebackup for full cluster resync
- Automatic replication recovery (v1.6)
- Dynamic promoted node discovery

This package is designed specifically for 2-node clusters and provides
enterprise-grade HA without the complexity of 3+ node setups.

%package doc
Summary:        PostgreSQL 2-Node High Availability OCF Resource Agent Documentation
Group:          Productivity/Clustering/HA

%description doc
Documentation for pgtwin (PostgreSQL Twin), a production-ready OCF resource
agent for managing PostgreSQL 17+ in a 2-node High Availability cluster using
Pacemaker and Corosync.


%prep
%setup -q

%build
# Nothing to build for shell script

%install
# Create OCF directory structure
install -d -m 0755 %{buildroot}%{_prefix}/lib/ocf/resource.d/heartbeat

# Install the OCF resource agent
install -m 0755 pgtwin %{buildroot}%{_prefix}/lib/ocf/resource.d/heartbeat/pgtwin
install -m 0755 pgtwin-migrate %{buildroot}%{_prefix}/lib/ocf/resource.d/heartbeat/pgtwin-migrate
install -m 0755 stallguard %{buildroot}%{_prefix}/lib/ocf/resource.d/heartbeat/stallguard
install -d -m 0755 %{buildroot}%{_sbindir}
install -m 0755 fence_pgtwin %{buildroot}%{_sbindir}/fence_pgtwin
# Container mode library, sourced by pgtwin from OCF_FUNCTIONS_DIR
install -d -m 0755 %{buildroot}%{_prefix}/lib/ocf/lib/heartbeat
install -m 0644 pgtwin-container-lib.sh %{buildroot}%{_prefix}/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh

# Install documentation
install -d -m 0755 %{buildroot}%{_docdir}/%{name}
install -m 0644 README.md %{buildroot}%{_docdir}/%{name}/
install -m 0644 CHANGELOG.md %{buildroot}%{_docdir}/%{name}/
install -m 0644 QUICKSTART.md %{buildroot}%{_docdir}/%{name}/
install -m 0644 CHEATSHEET.md %{buildroot}%{_docdir}/%{name}/
install -m 0644 PROJECT_SUMMARY.md %{buildroot}%{_docdir}/%{name}/
install -m 0644 LICENSE %{buildroot}%{_docdir}/%{name}/
install -m 0644 VERSION %{buildroot}%{_docdir}/%{name}/
install -m 0644 doc/* %{buildroot}%{_docdir}/%{name}/

%files
%defattr(-,root,root,-)
%dir %{_prefix}/lib/ocf
%dir %{_prefix}/lib/ocf/resource.d
%dir %{_prefix}/lib/ocf/resource.d/heartbeat
%dir %{_prefix}/lib/ocf/lib
%dir %{_prefix}/lib/ocf/lib/heartbeat
%{_prefix}/lib/ocf/resource.d/heartbeat/pgtwin
%{_prefix}/lib/ocf/resource.d/heartbeat/pgtwin-migrate
%{_prefix}/lib/ocf/resource.d/heartbeat/stallguard
%{_prefix}/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh
%{_sbindir}/fence_pgtwin
%license %{_docdir}/%{name}/LICENSE

%files doc
%dir %{_docdir}/%{name}
# all of README.md, CHANGELOG.md, QUICKSTART.md, ... and doc/*.md
%doc %{_docdir}/%{name}/*.md
%doc %{_docdir}/%{name}/VERSION

%changelog
