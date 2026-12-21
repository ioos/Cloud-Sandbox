#!/usr/bin/env python3
"""Cloud image operations called by create_image.sh."""

import argparse
import os
import re
import sys
import traceback

DEBUG = True


def main():
    # Keep the original three positional arguments for direct AWS callers.
    parser = argparse.ArgumentParser(description="Create a worker boot image")
    parser.add_argument("instance", help="AWS instance ID or GCP instance name")
    parser.add_argument("image_name")
    parser.add_argument("project_tag")
    parser.add_argument("--project", help="GCP project ID")
    parser.add_argument("--zone", help="GCP instance zone")
    args = parser.parse_args()

    if args.project and args.zone:
        image_id = create_gcp_image(args)
    elif args.project or args.zone:
        parser.error("GCP requires both --project and --zone")
    else:
        image_id = create_aws_image(args)
    print(f"image_id: {image_id}")


def create_aws_image(args):
    snapshot_id = create_snapshot(args.instance, args.image_name, args.project_tag)
    if not snapshot_id:
        sys.exit("Could not create the AWS snapshot")
    print(f"snapshot_id: {snapshot_id}")

    image_id = create_image_from_snapshot(snapshot_id, args.image_name)
    if not image_id:
        sys.exit("Could not register the AMI")
    return image_id


def create_gcp_image(args):
    from google.cloud import compute_v1

    boot_disk = gcp_boot_disk(compute_v1, args)
    snapshot = gcp_snapshot(compute_v1, args, boot_disk)
    return gcp_image(compute_v1, args.project, snapshot)


def gcp_image_name(name):
    # Existing setup scripts supply names with capitals and underscores.
    # Reserve space for the suffix within Compute Engine's 63-character limit.
    prefix = re.sub(r"[^a-z0-9-]+", "-", name.lower()).strip("-")
    if not prefix:
        sys.exit("Supply an image name containing letters or digits")
    if prefix[0].isdigit():
        prefix = "image-" + prefix
    if len(prefix) > 58:
        sys.exit("Use a shorter GCP image name (58 characters before -node)")
    return prefix + "-node"


def gcp_boot_disk(compute, args):
    instance = compute.InstancesClient().get(
        project=args.project, zone=args.zone, instance=args.instance
    )
    # The head also has an NFS disk. Attachment order is not a boot indicator.
    sources = [disk.source for disk in instance.disks if disk.boot]
    if len(sources) != 1 or not sources[0]:
        sys.exit(f"Expected exactly one boot disk on {args.instance}")
    return sources[0]


def wait_for_operation(operation):
    operation.result(timeout=1800)
    if operation.error_code:
        sys.exit(f"Compute operation {operation.name} failed: {operation.error_message}")


def gcp_snapshot(compute, args, boot_disk):
    name = gcp_image_name(args.image_name)
    project_label = re.sub(r"[^a-z0-9_-]", "-", args.project_tag.lower())[:63]
    snapshot = compute.Snapshot(
        name=name,
        source_disk=boot_disk,
        labels={"project": project_label},
        description="Cloud Sandbox worker boot disk",
    )
    client = compute.SnapshotsClient()
    print(f"Creating snapshot {name} from {boot_disk}", file=sys.stderr)
    wait_for_operation(client.insert(project=args.project, snapshot_resource=snapshot))
    saved = client.get(project=args.project, snapshot=name)
    if saved.status != "READY":
        sys.exit(f"Snapshot {name} has status {saved.status}")
    return saved


def gcp_image(compute, project, snapshot):
    # The snapshot and image use the same name in separate resource collections.
    image = compute.Image(
        name=snapshot.name,
        source_snapshot=snapshot.self_link,
        guest_os_features=snapshot.guest_os_features,
        labels=dict(snapshot.labels),
        description="Cloud Sandbox compute node",
    )
    client = compute.ImagesClient()
    print(f"Creating image from snapshot {snapshot.name}", file=sys.stderr)
    wait_for_operation(client.insert(project=project, image_resource=image))
    saved = client.get(project=project, image=image.name)
    if saved.status != "READY":
        sys.exit(f"Image {image.name} has status {saved.status}")
    return f"projects/{project}/global/images/{saved.name}"


def create_snapshot(instance_id: str, name_tag: str, project_tag: str):
  ''' NOTE: Run 'sync' on filesystem to flush the disk cache before running this ''' 

  # print(f"create_snapshot: instance_id: {instance_id}, name_tag: {name_tag}, project_tag: {project_tag}")

  import boto3
  ec2 = boto3.client('ec2', region_name=os.getenv('AWS_DEFAULT_REGION', 'us-east-2'))

  description = f"Created by IOOS Cloud Sandbox for AMI"
  try: 
    response = ec2.create_snapshots(
      Description=description,
      InstanceSpecification={
          'InstanceId': instance_id,
          'ExcludeBootVolume': False
      },
      TagSpecifications=[
          {
              'ResourceType': 'snapshot',
              'Tags': [
                  { 'Key': 'Name', 'Value': name_tag },
                  { 'Key': 'Project', 'Value': project_tag }
              ]
          }
      ],
      DryRun=False
      # CopyTagsFromSource='volume'
    )
  except Exception as e:
    print(str(e), file=sys.stderr)
    traceback.print_stack()
    return None

  snapshot_id = response['Snapshots'][0]['SnapshotId']
  return snapshot_id


def create_image_from_snapshot(snapshot_id: str, image_name: str):
  print(f"create_image_from_snapshot: snapshot_id: {snapshot_id}, image_name: {image_name}")

  # image_name needs to be unique
  # Region must be defined in AWS_DEFAULT_REGION env var

  import boto3
  region = os.getenv('AWS_DEFAULT_REGION', 'us-east-2')
  ec2 = boto3.client('ec2', region_name=region)

  description = f"Created by IOOS Cloud Sandbox from snapshot: {snapshot_id}"

  root_mapping = {
    'DeviceName': '/dev/sda1',
    'Ebs': {
      'DeleteOnTermination': True,
      'SnapshotId': snapshot_id,
      'VolumeType': 'gp3'
    }
  }

  try:
    resrc = boto3.resource('ec2', region_name=region)
    snapshot = resrc.Snapshot(snapshot_id)

    # Wait for snapshot to be created 
    # wait_until will throw an exception after 10 minutes
    maxtries=5
    tries=1
    while tries <= maxtries:
      print(f"Waiting for snapshot creation ... do not make any changes to the root volume.")
      try:
      
        snapshot.wait_until_completed()
        break
      except Exception as e:
        tries += 1
        if tries == maxtries:
          print(f"Error waiting for AWS snapshot: {e}", file=sys.stderr)
          return None
        else:
            print(f"... still waiting for snapshot creation to complete: tries:{tries} of maxtries:{maxtries}")

  except Exception as e:
    print("Exception: " + str(e), file=sys.stderr)
    if DEBUG: traceback.print_stack()
    return None  
 
  response=''
  try:
    response = ec2.register_image(
      Architecture='x86_64',
      BlockDeviceMappings=[ root_mapping ],
      Description=description,
      #DryRun=True,
      EnaSupport=True,
      Name=image_name,
      RootDeviceName='/dev/sda1',
      VirtualizationType='hvm'
    )
  except Exception as e:
    print("Exception: " + str(e), file=sys.stderr)
    if DEBUG: traceback.print_stack()
    return None

  image_id = response['ImageId']

  # Give it a Name tag also
  ec2.create_tags(
    Resources=[ image_id ],
    Tags=[ { 'Key': 'Name',
             'Value': image_name } ])

  print(f"AMI Image ID: {image_id}")
  return image_id


if __name__ == "__main__":
    main()
