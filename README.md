# 5G Registration Lab: Open5GS + UERANSIM + Wireshark

A small standalone 5G lab running on a single laptop (Windows, WSL2 Ubuntu 26.04). I built a 5G core network and a simulated gNB/UE, captured the registration procedure, and analysed both a successful registration and a deliberately broken authentication (wrong key K) down to the root cause.

**Goal:** learn how 5G RAN and Core talk to each other (NGAP, NAS, GTP-U) by reading real messages instead of only reading specs.

## Architecture

```
UE (nr-ue) --radio sim--> gNB (nr-gnb) --NGAP/SCTP (N2)--> AMF
                              |                              |  HTTP/2 SBI
                              |                          AUSF, UDM/UDR (MongoDB), SMF
                              +----GTP-U (N3)----------------> UPF --> ogstun --> NAT --> Internet
```

| Component | Software | Role |
|---|---|---|
| 5G Core | Open5GS 2.8.0 | AMF, AUSF, UDM/UDR, SMF, UPF, NRF... |
| Subscriber DB | MongoDB 8.0 | 10 test subscribers (IMSI 999700000000001-010) |
| gNB + UE | UERANSIM v3.4.0 | Simulated base station and phone |
| Analysis | Wireshark, tshark, tcpdump | Capture and decode NGAP / NAS / GTP-U |

Test network: PLMN 999/70, TAC 1. UE and gNB talk over a veth pair, with the UE running in its own network namespace (see "Problems solved").

## Repository layout

```
configs/    UE, gNB and Open5GS (AMF, SMF, UPF) configuration, including the wrong-key UE config
captures/   reg_ok.pcap (successful registration + ping), reg_fail.pcap (MAC failure)
logs/       AMF log excerpt for the failure case
docs/images Wireshark screenshots used below
scripts/    setup_lab.sh (forwarding, NAT, UE network namespace)
```

## How to reproduce

1. Install MongoDB and Open5GS (PPA `ppa:open5gs/latest`), add subscribers with `open5gs-dbctl`.
2. Build UERANSIM (`make -j$(nproc)`).
3. Run `sudo scripts/setup_lab.sh` (IP forwarding, NAT for 10.45.0.0/16, namespace `ue1`).
4. Set `linkIp: 10.10.0.1` in the gNB config and `gnbSearchList: 10.10.0.1` in the UE config (files in `configs/`).
5. Start capture: `tcpdump -i any -w reg_ok.pcap`
6. Start gNB: `./build/nr-gnb -c config/open5gs-gnb.yaml`
7. Start UE inside the namespace: `ip netns exec ue1 ./build/nr-ue -c config/open5gs-ue.yaml`
8. Test data path: `ip netns exec ue1 ping -I uesimtun0 8.8.8.8`

Wireshark filters used: `ngap`, `nas-5gs`, `gtp`.

## Result 1: Successful registration (`captures/reg_ok.pcap`)

![Registration](docs/images/01_registration_ok.png)

| Packet | Message | Meaning |
|---|---|---|
| 363, 365 | NGSetupRequest / Response | gNB introduces itself to the AMF (N2 over SCTP, port 38412) |
| 634 | InitialUEMessage, Registration request | UE asks to join the network |
| 806, 809 | Authentication request / response | 5G-AKA challenge answered correctly using K |
| 848, 851 | Security mode command / complete | NAS integrity protection activated |
| 969, 970 | InitialContextSetupRequest / Response | Registration accept delivered to the UE |
| 1090 | HTTP/2 POST `/namf-comm/v1/ue-contexts/.../n1-n2-messages` | AMF-SMF service-based interface carrying the PDU session accept |
| 1098, 1106 | PDUSessionResourceSetupRequest / Response | gNB sets up the GTP-U tunnel |

The UE got IP `10.45.0.x` and the data path worked: 4/4 pings to the UPF (`10.45.0.1`, about 2.7 ms) and 4/4 pings to `8.8.8.8` (about 34 ms).

![GTP-U](docs/images/03_gtp_ping.png)

User data travels inside GTP-U: outer UDP 2152 between gNB (`127.0.0.1`) and UPF (`127.0.0.7`), inner IP/ICMP from the UE (`10.45.0.4`).

## Result 2: Authentication failure, root cause analysis (`captures/reg_fail.pcap`)

I changed one hex digit of the UE key K (`...A6BC` to `...A6BD`) and started the UE again.

![MAC failure](docs/images/02_mac_failure.png)

| Packet | Message |
|---|---|
| 254 | Registration request |
| 416 | Authentication request (RAND, AUTN from the network) |
| 419 | **Authentication failure, 5GMM cause 20 (MAC failure)** |
| 420 | Authentication reject |

Evidence from three independent sources:

- **pcap:** after the Authentication request, the UE answers with Authentication failure (NAS bytes `7e 00 59 14`: `59` = Authentication failure, `14` hex = 20 = MAC failure), then the AMF rejects.
- **UE log:** `AUTN validation MAC mismatch. expected [819E485D21EFA16D] received [AF49D11255C391BE]`.
- **AMF log:** `Authentication failure [20]` and `Authentication failure(MAC failure)`, then `Authentication reject` (`logs/amf_auth_failure_excerpt.log`).

**Root cause:** the UE and the network use different keys K. The UE recomputes the MAC from its own K and it does not match the MAC the network computed with the K stored in the subscriber database.

**Ruled out:** NG Setup succeeded, the AMF recognised the SUCI ("known UE"), and the request reached the Authentication step, so the radio link, gNB configuration and subscriber lookup are fine.

**Fix:** restore the correct K, after which registration succeeds as in Result 1.

**Related note:** on the very first run the UE reported `Authentication Failure due to SQN out of range` (synchronisation failure). The network resynchronised the sequence number and the second Authentication request succeeded. This looks similar but is different from MAC failure: SQN failure means same key, out-of-sync counter (recoverable); MAC failure means different keys (registration rejected). This first run is in my terminal logs, not in the pcaps above.

## Problems solved along the way

| Problem | Cause | Fix |
|---|---|---|
| UE log: `Could not open '/etc/iproute2/rt_tables'`, no `uesimtun0` | Ubuntu 26.04 no longer ships this file | Create the file (done in `setup_lab.sh`) |
| Registration OK but ping fails, even to the UPF | UE and core on the same host: Linux treats the UE address `10.45.0.x` as a local address, so replies never go back into the tunnel (`ip route get` showed `local ... dev lo`) | Run the UE in a separate network namespace (`ue1`) connected by a veth pair |

I found the second one by checking each hop in turn: GTP-U packets left the gNB (tcpdump on `lo`, port 2152), reached `ogstun`, but no reply came back, then `ip route get` showed the reply was routed locally.

## Notes

- Keys (K, OPc) and IMSIs in this repository are the public default test values of Open5GS/UERANSIM on the test PLMN 999/70.
- `tcpdump -i any` also records unrelated loopback traffic (PFCP heartbeats, internal HTTP/2); filter with `ngap`, `nas-5gs` or `gtp`.

## Possible next steps

- Script to extract per-phase timing (Registration to Accept to PDU session) from the pcap with tshark and pandas, for one UE and for many UEs.
- Compare more failure cases (unknown IMSI, wrong PLMN) against the 3GPP specs (TS 23.502, TS 24.501).
