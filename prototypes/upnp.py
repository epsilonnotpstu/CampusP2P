"""Small UPnP helper: asks the home router about, opens and closes one TCP port."""
import re, urllib.error, urllib.parse, urllib.request

DESC = "http://192.168.0.1:1900/igd.xml"
SVC = "urn:schemas-upnp-org:service:WANIPConnection:1"


def _control_url():
    x = urllib.request.urlopen(DESC, timeout=4).read().decode(errors="replace")
    for s in re.findall(r"<service>.*?</service>", x, re.S):
        if SVC in s:
            return urllib.parse.urljoin(DESC, re.search(r"<controlURL>(.*?)<", s).group(1).strip())
    raise RuntimeError("router has no WANIPConnection service")


def call(action, **args):
    body = "".join(f"<{k}>{v}</{k}>" for k, v in args.items())
    env = (f'<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
           f's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
           f'<u:{action} xmlns:u="{SVC}">{body}</u:{action}></s:Body></s:Envelope>')
    req = urllib.request.Request(_control_url(), env.encode(),
                                 {"Content-Type": "text/xml", "SOAPAction": f'"{SVC}#{action}"'})
    try:
        r = urllib.request.urlopen(req, timeout=5).read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        t = e.read().decode(errors="replace")
        code = re.search(r"<errorCode>(\d+)<", t)
        raise RuntimeError(f"{action}: router error {code.group(1) if code else e.code}") from None
    return dict(re.findall(r"<(New\w+)>(.*?)<", r))


def wan_ip():
    return call("GetExternalIPAddress")["NewExternalIPAddress"]


def show(port, proto="TCP"):
    try:
        return call("GetSpecificPortMappingEntry", NewRemoteHost="", NewExternalPort=port, NewProtocol=proto)
    except RuntimeError as e:
        return str(e)


def open_port(port, lan_ip, seconds, proto="TCP"):
    call("AddPortMapping", NewRemoteHost="", NewExternalPort=port, NewProtocol=proto, NewInternalPort=port,
         NewInternalClient=lan_ip, NewEnabled=1, NewPortMappingDescription="CampusP2P-test",
         NewLeaseDuration=seconds)


def close_port(port, proto="TCP"):
    call("DeletePortMapping", NewRemoteHost="", NewExternalPort=port, NewProtocol=proto)
