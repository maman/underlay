# The guest agent, its per-session helpers and camera receiver, built as a
# Fedora aarch64 RPM from the checkout's Rust workspace and guest sources.
%global debug_package %{nil}

Name: underlay-agent
Version: 0.1.0
Release: 35%{?dist}
Summary: Underlay guest agent and camera receiver
License: GPL-3.0-only
URL: https://github.com/seg6/underlay
ExclusiveArch: aarch64

BuildRequires: cargo
BuildRequires: gcc
BuildRequires: kmod-devel
BuildRequires: rust
Requires: kmod-libs
Requires: systemd

Source0: underlay-agent-workspace.tar.gz
Source1: webcam.c
Source2: underlay-agent.service
Source3: underlay-webcam.socket
Source4: underlay-webcam@.service
Source5: org.underlay.Host.conf
Source6: 72-underlay-camera.rules
Source7: underlay-login-key.service
Source8: underlay-clock.service

%description
The guest side of Underlay: power, clock, battery, clipboard, input,
ports, commands and camera sharing for the Mac, plus the mac-open helper.

%prep
%setup -q -c -T -n %{name}-%{version}
tar -xzf %{SOURCE0} -C %{_builddir}/%{name}-%{version}

%build
cd %{_builddir}/%{name}-%{version}
export CARGO_TARGET_DIR=%{_builddir}/%{name}-%{version}/target
cargo build --locked --release -p underlay-agent
cc -std=c17 -Wall -Wextra %{optflags} %{SOURCE1} -lkmod -o webcam

%install
cd %{_builddir}/%{name}-%{version}
install -Dm755 target/release/underlay-agent %{buildroot}/usr/lib/underlay/underlay-agent
install -Dm755 webcam %{buildroot}/usr/lib/underlay/webcam
install -d %{buildroot}/usr/bin
ln -s ../lib/underlay/underlay-agent %{buildroot}/usr/bin/mac-open
install -Dm644 %{SOURCE2} %{buildroot}/usr/lib/systemd/system/underlay-agent.service
install -Dm644 %{SOURCE7} %{buildroot}/usr/lib/systemd/system/underlay-login-key.service
install -Dm644 %{SOURCE8} %{buildroot}/usr/lib/systemd/system/underlay-clock.service
install -Dm644 %{SOURCE3} %{buildroot}/usr/lib/systemd/system/underlay-webcam.socket
install -Dm644 %{SOURCE4} %{buildroot}/usr/lib/systemd/system/underlay-webcam@.service
install -Dm644 %{SOURCE5} %{buildroot}/usr/share/dbus-1/system.d/org.underlay.Host.conf
install -Dm644 %{SOURCE6} %{buildroot}/usr/lib/udev/rules.d/72-underlay-camera.rules

%files
/usr/bin/mac-open
/usr/lib/underlay/underlay-agent
/usr/lib/underlay/webcam
/usr/lib/systemd/system/underlay-agent.service
/usr/lib/systemd/system/underlay-login-key.service
/usr/lib/systemd/system/underlay-clock.service
/usr/lib/systemd/system/underlay-webcam.socket
/usr/lib/systemd/system/underlay-webcam@.service
/usr/share/dbus-1/system.d/org.underlay.Host.conf
/usr/lib/udev/rules.d/72-underlay-camera.rules
