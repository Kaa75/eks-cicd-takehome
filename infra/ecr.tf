resource "aws_ecr_repository" "app" {
  name = var.ecr_repository_name

  # A tag (the git SHA) can never be overwritten: what was tested is what runs.
  image_tag_mutability = "IMMUTABLE"

  # Basic vulnerability scan on every push.
  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.main.arn
  }
}

# Keep the 20 newest images (enough to roll back), expire older ones to cap storage cost.
resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep last 20 images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 20
      }
      action = { type = "expire" }
    }]
  })
}
