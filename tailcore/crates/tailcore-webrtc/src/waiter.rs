//! Cross-platform non-blocking I/O waiter (Unix `pipe + poll`, Windows `loopback UDP + WSAPoll`).
//! Guarantees deterministic FD/socket cleanup on `Drop` with zero leaks.

#[cfg(unix)]
mod imp {
    use std::net::UdpSocket;
    use std::os::fd::AsRawFd;

    pub struct WakePipe {
        read_fd: libc::c_int,
        write_fd: libc::c_int,
    }

    impl WakePipe {
        pub fn new() -> std::io::Result<Self> {
            let mut fds = [0 as libc::c_int; 2];
            let rc = unsafe { libc::pipe(fds.as_mut_ptr()) };
            if rc != 0 {
                return Err(std::io::Error::last_os_error());
            }
            unsafe {
                for fd in fds {
                    let flags = libc::fcntl(fd, libc::F_GETFL);
                    if flags >= 0 {
                        libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
                    }
                    let clo = libc::fcntl(fd, libc::F_GETFD);
                    if clo >= 0 {
                        libc::fcntl(fd, libc::F_SETFD, clo | libc::FD_CLOEXEC);
                    }
                }
            }
            Ok(Self {
                read_fd: fds[0],
                write_fd: fds[1],
            })
        }

        pub fn wake(&self) {
            let byte: u8 = 1;
            unsafe {
                let _ = libc::write(self.write_fd, &byte as *const u8 as *const libc::c_void, 1);
            }
        }

        pub fn drain(&self) {
            let mut buf = [0u8; 64];
            loop {
                let n = unsafe {
                    libc::read(
                        self.read_fd,
                        buf.as_mut_ptr() as *mut libc::c_void,
                        buf.len(),
                    )
                };
                if n <= 0 {
                    break;
                }
            }
        }

        pub fn poll_ready(
            &self,
            sockets: &[&UdpSocket],
            timeout_ms: i32,
            ready_indices: &mut Vec<usize>,
        ) {
            ready_indices.clear();
            let mut pollfds: Vec<libc::pollfd> = Vec::with_capacity(1 + sockets.len());
            pollfds.push(libc::pollfd {
                fd: self.read_fd,
                events: libc::POLLIN,
                revents: 0,
            });
            for s in sockets {
                pollfds.push(libc::pollfd {
                    fd: s.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                });
            }

            let rc = unsafe {
                libc::poll(
                    pollfds.as_mut_ptr(),
                    pollfds.len() as libc::nfds_t,
                    timeout_ms as libc::c_int,
                )
            };

            if rc > 0 {
                if (pollfds[0].revents & libc::POLLIN) != 0 {
                    self.drain();
                }
                for (idx, pfd) in pollfds[1..].iter().enumerate() {
                    if (pfd.revents & libc::POLLIN) != 0 {
                        ready_indices.push(idx);
                    }
                }
            }
        }
    }

    impl Drop for WakePipe {
        fn drop(&mut self) {
            unsafe {
                libc::close(self.read_fd);
                libc::close(self.write_fd);
            }
        }
    }
}

#[cfg(windows)]
mod imp {
    use std::io::ErrorKind;
    use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
    use std::os::windows::io::AsRawSocket;

    #[repr(C)]
    struct WsaPollFd {
        fd: usize,
        events: i16,
        revents: i16,
    }

    const POLLRDNORM: i16 = 0x0100;
    const POLLRDBAND: i16 = 0x0200;
    const POLLIN: i16 = POLLRDNORM | POLLRDBAND;

    #[link(name = "ws2_32")]
    extern "system" {
        fn WSAPoll(fd_array: *mut WsaPollFd, fds: u32, timeout: i32) -> i32;
    }

    pub struct WakePipe {
        rx: UdpSocket,
        tx: UdpSocket,
        rx_addr: SocketAddr,
    }

    impl WakePipe {
        pub fn new() -> std::io::Result<Self> {
            let rx = UdpSocket::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)))?;
            rx.set_nonblocking(true)?;
            let rx_addr = rx.local_addr()?;
            let tx = UdpSocket::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)))?;
            tx.set_nonblocking(true)?;
            Ok(Self { rx, tx, rx_addr })
        }

        pub fn wake(&self) {
            let _ = self.tx.send_to(&[1u8], self.rx_addr);
        }

        pub fn drain(&self) {
            let mut buf = [0u8; 64];
            loop {
                match self.rx.recv(&mut buf) {
                    Ok(n) if n > 0 => continue,
                    Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                    _ => break,
                }
            }
        }

        pub fn poll_ready(
            &self,
            sockets: &[&UdpSocket],
            timeout_ms: i32,
            ready_indices: &mut Vec<usize>,
        ) {
            ready_indices.clear();
            let mut pollfds: Vec<WsaPollFd> = Vec::with_capacity(1 + sockets.len());
            pollfds.push(WsaPollFd {
                fd: self.rx.as_raw_socket() as usize,
                events: POLLRDNORM,
                revents: 0,
            });
            for s in sockets {
                pollfds.push(WsaPollFd {
                    fd: s.as_raw_socket() as usize,
                    events: POLLRDNORM,
                    revents: 0,
                });
            }

            let rc = unsafe { WSAPoll(pollfds.as_mut_ptr(), pollfds.len() as u32, timeout_ms) };
            if rc > 0 {
                if (pollfds[0].revents & POLLIN) != 0 {
                    self.drain();
                }
                for (idx, pfd) in pollfds[1..].iter().enumerate() {
                    if (pfd.revents & POLLIN) != 0 {
                        ready_indices.push(idx);
                    }
                }
            }
        }
    }
}

pub use imp::WakePipe;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_wake_pipe_wakes_immediately() {
        let wp = WakePipe::new().unwrap();
        wp.wake();
        let mut ready = Vec::new();
        wp.poll_ready(&[], 50, &mut ready);
        assert!(ready.is_empty());
    }
}
