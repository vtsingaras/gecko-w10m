"""Generate a target-specific manifest and verify the VCLibs framework identity."""

import sys
import zipfile
from xml.etree import ElementTree as ET

APPX = 'http://schemas.microsoft.com/appx/manifest/foundation/windows10'
RESTRICTED = 'http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities'
MICROSOFT = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'


def stage(template, destination, vclibs, arch, version, publisher):
    with zipfile.ZipFile(vclibs) as archive:
        framework = ET.fromstring(archive.read('AppxManifest.xml'))
    runtime = framework.find('{*}Identity')
    if (runtime is None or runtime.get('Name') != 'Microsoft.VCLibs.140.00'
            or runtime.get('Publisher') != MICROSOFT or runtime.get('ProcessorArchitecture') != arch):
        raise ValueError(f'Wrong VCLibs framework for {arch}')
    if framework.findtext('.//{*}Framework') != 'true':
        raise ValueError(f'{vclibs} is not a framework package')

    for _, namespace in ET.iterparse(template, events=['start-ns']):
        ET.register_namespace(*namespace)
    manifest = ET.parse(template)
    root = manifest.getroot()
    root.set('IgnorableNamespaces', root.get('IgnorableNamespaces').replace(' rescap', ''))
    root.find('{*}Identity').attrib.update(
        Name='UniWeb.LumiaLab', Publisher=publisher, Version=version, ProcessorArchitecture=arch,
    )
    root.find('.//{*}PublisherDisplayName').text = 'UniWeb Lumia Lab'
    phone_id = root.find('{*}PhoneIdentity')
    if arch == 'arm':
        phone_id.set('PhoneProductId', '6f8ecc29-c972-4515-bf6d-28ed2d3ff43c')
    else:
        root.remove(phone_id)
        root.set('IgnorableNamespaces', root.get('IgnorableNamespaces').replace(' mp', ''))
    dependencies = root.find('{*}Dependencies')
    for family in dependencies.findall('{*}TargetDeviceFamily'):
        dependencies.remove(family)
    platform, minimum = ('Mobile', '15254') if arch == 'arm' else ('Desktop', '19041')
    ET.SubElement(dependencies, f'{{{APPX}}}TargetDeviceFamily', {
        'Name': f'Windows.{platform}', 'MinVersion': f'10.0.{minimum}.0',
        'MaxVersionTested': f'10.0.{minimum}.0',
    })
    ET.SubElement(dependencies, f'{{{APPX}}}PackageDependency', {
        'Name': runtime.get('Name'), 'Publisher': runtime.get('Publisher'),
        'MinVersion': runtime.get('Version'),
    })
    capabilities = root.find('{*}Capabilities')
    for capability in list(capabilities):
        if capability.tag.startswith(f'{{{RESTRICTED}}}'):
            capabilities.remove(capability)
    manifest.write(destination, encoding='utf-8', xml_declaration=True)


if __name__ == '__main__':
    stage(*sys.argv[1:])\n