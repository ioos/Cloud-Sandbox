
gcloud auth list --filter=status:ACTIVE

head_node=$(terraform output -raw instance_name)
project_id=$(terraform output -raw project_id)
zone=$(terraform output -raw availability_zone)

gcloud compute scp "${head_node}:~/.ssh/id_rsa.pub" /tmp/mpi_id_rsa.pub \
    --project="$project_id" --zone="$zone" --tunnel-through-iap

ssh-keygen -lf /tmp/mpi_id_rsa.pub

gcloud compute os-login ssh-keys add \
    --key-file=/tmp/mpi_id_rsa.pub \
    --ttl=24h

gcloud compute os-login ssh-keys list
