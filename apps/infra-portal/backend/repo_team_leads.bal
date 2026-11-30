// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import infra_portal.database as db;
import infra_portal.github as gh;
import infra_portal.scim;

import ballerina/http;
import ballerina/log;

# Sync active organizations' GitHub teams into repo_team_leads.
# Adds missing teams, fills empty or fallback lead emails from maintainers via SCIM,
# and deactivates teams that no longer exist or belong to inactive organizations.
#
# + return - Added/updated/deactivated counts, or InternalServerError
isolated function syncRepoTeamLeads() returns db:RepoTeamLeadSyncResult|http:InternalServerError {
    db:Organization[]|error organizations = db:getOrganizations();
    if organizations is error {
        log:printError("Error while fetching organizations!", organizations);
        return <http:InternalServerError>{body: {message: "Error while fetching organizations!"}};
    }

    db:RepoTeamLeadKey[]|error existingKeys = db:getRepoTeamLeadKeys();
    if existingKeys is error {
        log:printError("Error while fetching existing team leads!", existingKeys);
        return <http:InternalServerError>{body: {message: "Error while fetching existing team leads!"}};
    }

    map<string?> existingEmails = {};
    foreach db:RepoTeamLeadKey key in existingKeys {
        existingEmails[string `${key.organizationId}|${key.teamSlug}`] = key.leadEmail;
    }

    int|error deactivated = db:deactivateRepoTeamLeadsForInactiveOrgs();
    if deactivated is error {
        log:printError("Error while removing stale repo team leads!", deactivated);
        return <http:InternalServerError>{body: {message: "Error while removing stale repo team leads!"}};
    }
    int deactivatedCount = deactivated;

    map<string?> githubIdEmailCache = {};
    int addedCount = 0;
    int updatedCount = 0;
    foreach db:Organization org in organizations {
        gh:GitHubTeam[]|error teams = gh:getAllTeamsForOrganization(org.organizationName);
        if teams is error {
            log:printError("Error fetching GitHub teams", teams, organizationName = org.organizationName);
            continue;
        }
        map<boolean> fetchedSlugs = {};
        foreach gh:GitHubTeam team in teams {
            fetchedSlugs[team.slug] = true;
            string mapKey = string `${org.organizationId}|${team.slug}`;
            boolean isNew = !existingEmails.hasKey(mapKey);
            string? currentEmail = isNew ? () : existingEmails[mapKey];
            boolean needsLead = isNew
                || currentEmail is ()
                || currentEmail == ""
                || currentEmail == gh:defaultRepoTeamLeadEmail;
            if !needsLead {
                continue;
            }

            string? resolvedEmail = ();
            gh:TeamMember[]|error maintainers = gh:getTeamMaintainers(org.organizationName, team.slug);
            if maintainers is error {
                log:printWarn("Error fetching team maintainers", maintainers,
                    organizationName = org.organizationName, teamSlug = team.slug);
            } else {
                foreach gh:TeamMember maintainer in maintainers {
                    string idKey = maintainer.id.toString();
                    if githubIdEmailCache.hasKey(idKey) {
                        resolvedEmail = githubIdEmailCache[idKey];
                    } else {
                        string?|error mapped = scim:searchWorkEmailByGithubUserId(idKey);
                        if mapped is error {
                            log:printWarn("Asgardeo GitHub user id lookup failed", mapped,
                                githubUserId = idKey, githubLogin = maintainer.login);
                            githubIdEmailCache[idKey] = ();
                        } else {
                            githubIdEmailCache[idKey] = mapped;
                            resolvedEmail = mapped;
                        }
                    }
                    if resolvedEmail is string {
                        break;
                    }
                }
            }

            string leadEmail = resolvedEmail is string ? resolvedEmail : gh:defaultRepoTeamLeadEmail;
            if isNew {
                error? inserted = db:insertRepoTeamLead(org.organizationId, team.name, team.slug, leadEmail);
                if inserted is error {
                    log:printError("Error while inserting repo team lead!", inserted,
                        organizationName = org.organizationName, teamSlug = team.slug);
                    return <http:InternalServerError>{body: {message: "Error while inserting repo team lead!"}};
                }
                addedCount += 1;
            } else if leadEmail != currentEmail {
                int|error filled = db:fillRepoTeamLeadEmail(
                    org.organizationId, team.slug, currentEmail, leadEmail
                );
                if filled is error {
                    log:printError("Error while updating repo team lead!", filled,
                        organizationName = org.organizationName, teamSlug = team.slug);
                    return <http:InternalServerError>{body: {message: "Error while updating repo team lead!"}};
                }
                updatedCount += filled;
            }
        }
        foreach db:RepoTeamLeadKey key in existingKeys {
            if key.organizationId != org.organizationId || fetchedSlugs.hasKey(key.teamSlug) {
                continue;
            }
            int|error removed = db:deactivateRepoTeamLead(key.organizationId, key.teamSlug);
            if removed is error {
                log:printError("Error while removing stale repo team leads!", removed,
                    organizationId = key.organizationId, teamSlug = key.teamSlug);
                return <http:InternalServerError>{body: {message: "Error while removing stale repo team leads!"}};
            }
            deactivatedCount += removed;
        }
    }
    return {addedCount, deactivatedCount, updatedCount};
}

# Returns the submitted lead email when that person leads a team that has the repository.
#
# + organizationId - Organization id
# + orgName - GitHub organization login
# + repoName - Repository name
# + leadEmail - Lead email from the request payload
# + return - The payload email, () when no matching team has the repository, or error
isolated function leadEmailForRepository(
    int organizationId,
    string orgName,
    string repoName,
    string leadEmail
) returns string?|error {
    db:RepoTeamLead[] leads = check db:getRepoTeamLeadsForAccess(organizationId, leadEmail);
    foreach db:RepoTeamLead lead in leads {
        boolean hasRepo = check gh:teamHasRepository(orgName, lead.teamSlug, repoName);
        if hasRepo {
            return leadEmail;
        }
    }
    return ();
}

# Lead emails of teams in the organization that include the repository.
#
# + organizationId - Organization id
# + orgName - GitHub organization login
# + repoName - Repository name
# + return - Distinct lead emails, or error
isolated function leadEmailsForRepository(int organizationId, string orgName, string repoName)
    returns string[]|error {
    db:RepoTeamLead[] leads = check db:getRepoTeamLeadsForAccess(organizationId, ());
    string[] emails = [];
    map<boolean> seenEmail = {};
    map<boolean> teamHasRepoCache = {};
    foreach db:RepoTeamLead lead in leads {
        string? email = lead.leadEmail;
        if email is () || email.trim() == "" {
            continue;
        }
        string emailKey = email.toLowerAscii();
        if seenEmail.hasKey(emailKey) {
            continue;
        }
        string slugKey = lead.teamSlug.toLowerAscii();
        boolean hasRepo;
        if teamHasRepoCache.hasKey(slugKey) {
            hasRepo = teamHasRepoCache.get(slugKey);
        } else {
            boolean|error checked = gh:teamHasRepository(orgName, lead.teamSlug, repoName);
            if checked is error {
                log:printWarn("Skipping team while listing repository leads", checked,
                    organizationName = orgName, teamSlug = lead.teamSlug, repoName = repoName);
                teamHasRepoCache[slugKey] = false;
                continue;
            }
            hasRepo = checked;
            teamHasRepoCache[slugKey] = hasRepo;
        }
        if !hasRepo {
            continue;
        }
        seenEmail[emailKey] = true;
        emails.push(email);
    }
    return emails;
}
