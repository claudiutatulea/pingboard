# Private Docker registries (ECR), one per image: pingboard-api, pingboard-jobs.
# Lives in the "shared" stack, not dev: CI pushes on every merge to main, also
# while dev is destroyed.

resource "aws_ecr_repository" "image" {
  # for_each: one repository per element of the set, addressed by name:
  # aws_ecr_repository.image["api"]. (Unlike count, removing "api" from the
  # list can't shift and recreate "jobs".)
  for_each = var.components

  name = "${var.project}-${each.key}"

  # Immutable tags: once pingboard-api:<sha> exists, it can't be overwritten with
  # different content. The image you tested is the image that runs. (So no
  # "latest" tag: the git SHA is the version.)
  image_tag_mutability = "IMMUTABLE"

  # Basic scanning on push: free, AWS's own CVE scan (on top of Trivy in CI).
  image_scanning_configuration {
    scan_on_push = true
  }

  # Destroyable by design: `terraform destroy` deletes the repo even with images
  # in it. Images are rebuildable from git: CI pushes them again on the next merge.
  force_delete = true
}

# Housekeeping: keep the newest N images, delete untagged leftovers after a day.
# Storage is $0.10/GB-month; this keeps it at cents.
resource "aws_ecr_lifecycle_policy" "image" {
  for_each   = aws_ecr_repository.image
  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Delete untagged images (leftovers of failed pushes) after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep only the newest ${var.images_to_keep} images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = var.images_to_keep
        }
        action = { type = "expire" }
      },
    ]
  })
}
