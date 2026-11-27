# HabitLoop: A Multi-Tenant Activity Platform with External Integrations

## Business Goal

Create a community-oriented platform where users can track habits, join public or private challenges, and connect future integrations such as wearables or partner apps.

This integrated case study demonstrates how the same architecture can evolve to support multi-tenant usage, event-driven integrations, and stronger operational controls without changing the three-session structure.

## Session 1: Microservices Design

- **User Service:** Authentication and tenant-aware profile data.
- **Activity Service:** Habit setup and schedule rules.
- **Challenge Service:** Communities, invites, and participation.
- **Integration Service:** Wearable or partner event ingestion.
- **Analytics Service:** Completion trends, cohort insights, and streaks.
- **Recommendation Service:** Frequency and timing optimization.

## Session 2: Frontend Design

- SvelteKit routes for onboarding, dashboard, challenge feed, integrations, and recommendations.
- Reusable Lit or Stencil components for activity summaries, challenge cards, partner connection tiles, and chart widgets.
- Form actions for creating activities, accepting challenge invites, and linking external integrations.
- Dynamic dashboard updates after each activity log or external device event.
- A recommendations page that makes timing suggestions visible and actionable.
- Rune-based application state management.

## Session 3: AWS Deployment and Security

Deploy to AWS using the services and considerations below. Local development with LocalStack is separate from deployment to AWS; use LocalStack for API Gateway during local development.

- Amazon S3 for hosting and globally distributing the frontend application with low-latency access.
- Separate VPC segments for public access, application workloads, and data services to enforce network isolation and security boundaries.
- Application Load Balancer (ALB) in public subnets to route traffic securely to backend services running in private subnets.
- Amazon ECS for deploying and managing containerized microservices, with Auto Scaling to handle varying user activity and workload demands.
- Amazon ECR as a private container registry for storing and managing service images securely.
- Amazon RDS for transactional application data and Amazon DynamoDB for event-driven, high-throughput access patterns and aggregated analytics data.
- AWS EventBridge and AWS Lambda for event-driven automation such as integration event processing and asynchronous workflows.
- AWS Secrets Manager and application configuration management (ConfigMaps/environment variables) to keep secrets and configuration separate from application code and container images.
- IAM roles with least-privilege permissions for each service to ensure secure access to data and AWS resources.
- Security Groups, Network ACLs, private subnets, and HTTPS/TLS encryption to protect application traffic and minimize exposure.
- Amazon CloudWatch for centralized logging, metrics, dashboards, and alerts on latency, API failures, authentication issues, queue depth, and service restarts.

More information on AWS EventBridge: https://www.youtube.com/watch?v=277kmdC626Q

## End-to-End Flow

1. A user signs up and creates a habit.
2. The user joins a challenge and optionally connects a wearable device.
3. Wearable events are received by the Integration Service and stored in RDS.
4. EventBridge triggers Lambda to validate, enrich, and normalize incoming partner events.
5. Valid events are stored as activity logs.
6. Analytics summarizes consistency and challenge progress and stores data in DynamoDB.
7. The Recommendation Service suggests improved schedules and activity timing.
8. CloudWatch collects logs, metrics, and operational events from ECS workloads and Lambda functions.

## Trade-offs

- Multi-tenant integrations expand the platform’s scope, but raise data isolation and event-validation requirements.
- Event-driven architecture makes external data ingestion smoother, but requires idempotency and retry handling.
- Stronger network separation reduces blast radius, but makes debugging and observability more important.
